#!/bin/bash
# PreToolUse (Bash matcher) hook: refuse an agent Bash command that carries a gate-bypass token
# (dotfiles-linux-dev#1143).
#
# Why this exists: a repository gate (pre-commit hooks, check_gate_integrity.py) can be weakened
# only with the OWNER's justification. Nothing but prose stopped an agent from typing that
# justification itself (`gate-change-ok:` commit line, `GATE_CHANGE_OK=`) or skipping the hooks
# (`--no-verify`, `SKIP=`) — reproduced on blueprintx main (blueprintx#1333). The owner's own
# `! <command>` prompt line does not go through PreToolUse, so this hook only binds agents.
#
# Refused tokens:
#   - `--no-verify` on `git commit` / `git push` / `git merge`
#   - `GATE_CHANGE_OK=`
#   - `SKIP=` placed before `git` (pre-commit's hook-skip variable)
#   - a `gate-change-ok:` line in a `git commit` message — inline `-m` text, a heredoc, or a
#     `-F`/`--file` file the hook can read
#
# Hook I/O contract (same as commit_title_length_guard.sh): silent on stdout, speaks only through
# exit code + stderr (2 = block). Fails OPEN when it cannot parse (no jq, unreadable -F file).
#
# ponytail: the shared quote-aware tokenizer of lib/commit_command_matcher.sh, not a full shell
# parse. Each simple command is judged on its own words, so a quoted message or grep pattern
# mentioning `--no-verify` is one word and never trips it, while a quoted flag is seen. A token
# built by shell expansion or a `cd` that is not one absolute literal path can still slip through.
# Upgrade to a real shell parser only if that ever produces a real miss. Beyond the issue's named
# tokens it also refuses `git commit -n` (the short --no-verify), an unambiguous abbreviation of
# --no-verify (git accepts them) and `-c core.hooksPath=...`, all of which skip the same hooks.

set -u

command -v jq >/dev/null 2>&1 || { echo "BLOCKED: jq not found in PATH - guard fails closed (#1162). Install jq from a terminal outside this session (e.g. sudo apt install jq)." >&2; exit 2; }

# shellcheck source=lib/commit_command_matcher.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/commit_command_matcher.sh" || { echo "BLOCKED: cannot source lib/commit_command_matcher.sh (missing or unreadable) - guard fails closed (#1160)" >&2; exit 2; }

block() {
    {
        echo "BLOCKED: gate-bypass token in this command: $1"
        echo
        echo "Bypassing a repository gate (--no-verify, SKIP=, GATE_CHANGE_OK=, a gate-change-ok:"
        echo "commit line) is OWNER-ONLY. An agent must not type it, even when the gate looks wrong."
        echo "Fix what the gate flagged, or ask the owner. If the owner approves, they run the"
        echo "command themselves from the prompt with the '!' prefix, which skips this hook:"
        echo
        echo "  ! <command>"
    } >&2
    exit 2
}

# _msg_has_gate_line TEXT: a `gate-change-ok:` at the start of any line of TEXT.
_msg_has_gate_line() {
    printf '%s\n' "$1" | grep -qiE '^[[:space:]]*gate-change-ok:'
}

# _file_has_gate_line FILE: FILE is a readable message file holding such a line.
_file_has_gate_line() {
    [[ -f "$1" && -r "$1" ]] && grep -qiE '^[[:space:]]*gate-change-ok:' "$1"
}

# _has_expansion WORD: WORD carries shell expansion or a glob, so its real value is unknowable here.
_has_expansion() {
    [[ "$1" == *[\$\`~*?\[]* ]]
}

# _words_change_dir_unknowably: return 0 when the words of this simple command carry any construct
# that can change the directory other than a plain leading `cd <dir>`: a directory builtin or a
# wrapper (pushd popd builtin command eval exec env source), a shell started with -c, or subshell
# and substitution syntax. Inverted on purpose: anything not understood makes the directory
# unknown, instead of listing every spelling. On a `git commit` only the words BEFORE its
# arguments are read, so a quoted message or option value mentioning "cd" never trips it.
_words_change_dir_unknowably() {
    local n="${#_CMD_WORDS[@]}" i w
    ((_GB_SUB_AT >= 0)) && n=$_GB_SUB_AT
    for ((i = 0; i < n; i++)); do
        w="${_CMD_WORDS[i]}"
        case "$w" in
            *'('* | *')'* | *'{'* | *'}'* | *'`'*) return 0 ;;
            pushd | popd | builtin | command | eval | exec | env | source | sh | bash | zsh | dash | ksh) return 0 ;;
            cd) ((i == 0)) || return 0 ;;
        esac
    done
    return 1
}

# _note_cd_word: sets _GB_CD_SEEN when a dequoted word of this command (before a commit's own
# arguments) is, once any `( ) { } $ backtick` glued to it is dropped, a word that can change the
# directory: `cd`, pushd, popd, or a wrapper/shell that may run one. `c''d`, `\cd`, `(cd` all match;
# only the command word counts, after assignments and reserved words.
_note_cd_word() {
    local n="${#_CMD_WORDS[@]}" i w glue='[(){}$`]' redir='^[0-9]*[<>]'   # in variables: a `}` in the pattern would end the ${..}
    _GB_CMD_CD=0
    ((_GB_SUB_AT >= 0)) && n=$_GB_SUB_AT
    # `$(cd` / `(cd` / `` `cd ``: a word that opens a substitution counts wherever it stands
    for ((i = 0; i < n; i++)); do
        [[ "${_CMD_WORDS[i]}" == *['(`']* ]] || continue
        w="${_CMD_WORDS[i]//$glue/}"
        case "$w" in cd | pushd | popd) _GB_CD_SEEN=1; _GB_CMD_CD=1; return 0 ;; esac
    done
    for ((i = 0; i < n; i++)); do
        w="${_CMD_WORDS[i]//$glue/}"
        [[ -z "$w" || "$_CCM_RESERVED" == *" $w "* || "$w" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]] && continue   # `X=1 cd`, `if cd`
        # A command word the walk cannot read stands for anything, `cd` included: `.` (source), a
        # variable (`c=cd; $c /r`) or a redirection ahead of it (`2>/dev/null cd /r`). Unknown, fail closed.
        if [[ "${_CMD_WORDS[i]}" == *['$`']* || "${_CMD_WORDS[i]}" =~ $redir || "${_CMD_WORDS[i]}" == '&>'* || "$w" == . ]]; then
            _GB_CD_SEEN=1; _GB_CMD_CD=1; return 0
        fi
        case "$w" in
            cd | pushd | popd | builtin | command | eval | exec | env | source | .) _GB_CD_SEEN=1 ;;   # a child shell (`bash x.sh`) cannot move this one (#1198)
        esac
        return 0   # only the command word: `echo cd` and `git log --grep cd` change nothing
    done
}

# _note_cd: for a `cd` simple command (global _CMD_WORDS), move the tracked directory the way the
# shell will: a literal absolute path replaces it, a literal relative path is appended to it.
# `cd` with no argument, `cd -`, pushd/popd or an expanded path make it unknown until the next
# literal absolute `cd`.
_note_cd() {
    local first="${_CMD_WORDS[0]:-}" target
    # The tokenizer's own (dequoted) command word: `c''d`, `\cd`, `pu''shd` count like the plain word.
    _note_cd_word
    if ((_GB_CMD_CD)) && [[ "$first" != cd ]] || _words_change_dir_unknowably; then
        _GB_DIR_OK=0
        return 0
    fi
    [[ "$first" == cd ]] || return 0
    target="${_CMD_WORDS[1]:-}"
    # Only `cd <one literal dir>` is understood: any option word (-P -L -e -@ -- -) or extra
    # argument makes the directory unknown.
    if [[ -z "$target" || ${#_CMD_WORDS[@]} -ne 2 || "$target" == -* ]] || _has_expansion "$target"; then
        _GB_DIR_OK=0
    elif [[ "$target" == /* ]]; then
        _GB_DIR="$target"
        _GB_DIR_OK=1
    elif ((_GB_DIR_OK)) && [[ -n "$_GB_DIR" ]]; then
        _GB_DIR="$_GB_DIR/$target"
    else
        _GB_DIR_OK=0
    fi
}

# _commit_file_path FILE: sets _GB_FILE to FILE as this commit resolves it: an absolute path as is,
# a relative one from the tracked directory plus the commit's own `git -C`. Returns 1 when that
# directory cannot be known, so the caller fails closed.
_commit_file_path() {
    local f="$1" d="$_GB_DIR" c="$COMMIT_COMMAND_GIT_DIR"
    _GB_FILE="$f"
    [[ "$f" == /* ]] && return 0
    ((_GB_DIR_OK)) && [[ -n "$d" ]] || return 1
    if [[ -n "$c" ]]; then
        _has_expansion "$c" && return 1
        if [[ "$c" == /* ]]; then d="$c"; else d="$d/$c"; fi
    fi
    _GB_FILE="$d/$f"
}

block_unresolved() {
    {
        echo "BLOCKED: cannot tell which commit message file this git commit reads: $1"
        echo
        echo "The guard must read the file to check it for a gate-change-ok: line, and the path is"
        echo "relative to a directory (cd, pushd, git -C) it cannot resolve statically. Pass an"
        echo "absolute -F path, which never depends on the directory, and re-run the SAME commit."
    } >&2
    exit 2
}

# _set_value_options SUBCOMMAND: the options that take their value as the NEXT word, per
# subcommand, from `git <cmd> -h`. They differ: `-o` is --only (no value) on commit but
# --push-option (a value) on push, `-s` is a strategy on merge only. Attached spellings
# (`--message=x`, `-mx`) are single words and need no entry.
_set_value_options() {
    _VO_LONG=''
    _VO_SHORT=''
    case "$1" in
        commit)
            _VO_LONG=' --message --file --reedit-message --reuse-message --fixup --squash --author --date --cleanup --trailer --template --pathspec-from-file '
            _VO_SHORT='mFcCt' ;;
        push)
            _VO_LONG=' --push-option --repo --receive-pack --exec '
            _VO_SHORT='o' ;;
        merge)
            _VO_LONG=' --message --file --strategy --strategy-option --cleanup --into-name '
            _VO_SHORT='mFsX' ;;
    esac
}

# _cluster_parse SUBCOMMAND WORD: WORD is a short-option cluster (`-am`, `-nm`, `-mx`). Walks the
# letters like git: sets _CL_LETTER to the first value-taking letter ('' when none) and
# _CL_ATTACHED to the rest of the word after it (its own value, `-mx`). On commit, a cluster
# holding `n` before that letter is --no-verify and is refused.
_cluster_parse() {
    local sub="$1" letters="${2#-}" i ch
    _CL_LETTER=''
    _CL_ATTACHED=''
    for ((i = 0; i < ${#letters}; i++)); do
        ch="${letters:i:1}"
        [[ "$sub" == commit && "$ch" == n ]] && block "git commit -n (short for --no-verify)"
        if [[ "$_VO_SHORT" == *"$ch"* ]]; then
            _CL_LETTER="$ch"
            _CL_ATTACHED="${letters:i+1}"
            return 0
        fi
    done
    return 0
}

# _bind_openers: sets _CMD_HD_FIRST/_CMD_HD_LAST to the heredocs (numbered in opener order) that
# the current simple command opens. The quote-aware scanner reports each opener's command ordinal
# (_GB_HD_ORD); this callback's own ordinal comes from the tokenizer. The tokenizer drops quotes,
# so it cannot tell `'<<FAKE'` from a real opener and is NOT used to find them. A bound command
# must hold a word containing `<<`, else the two views drifted: _GB_BIND_BAD makes main() refuse.
_bind_openers() {
    local k seq=$_GB_CMD_SEQ w has=0
    _GB_CMD_SEQ=$((seq + 1))
    _CMD_HD_FIRST=0
    _CMD_HD_LAST=-1
    for ((k = 0; k < ${#_GB_HD_ORD[@]}; k++)); do
        [[ "${_GB_HD_ORD[k]}" == "$seq" ]] || continue
        ((_CMD_HD_LAST < 0)) && _CMD_HD_FIRST=$k
        _CMD_HD_LAST=$k
        _GB_HD_BOUND=$((_GB_HD_BOUND + 1))
    done
    ((_CMD_HD_LAST >= 0)) || return 0
    for w in "${_CMD_WORDS[@]}"; do
        [[ "$w" == *'<<'* ]] && has=1
    done
    ((has)) || _GB_BIND_BAD=1
}

# _record_msg KIND VALUE: remember one message source (m = inline message, f = -F file) of the
# current commit. Filled by the ONE option parse in _scan_words, read by _scan_commit_message.
_record_msg() {
    _MA_KIND+=("$1")
    _MA_VAL+=("$2")
}

# Inner shell text (dotfiles-linux-dev#1150): the string argument of `sh -c`, `bash -c` (also
# `-lc` and any option cluster holding `c`), and the joined arguments of `eval`, is itself a
# command line. It is never evaluated: _queue_inner_shell only records it, and
# _scan_inner_texts scans each recorded text with the same scanner, _GB_MAX_DEPTH levels deep.
_GB_MAX_DEPTH=3
_GB_DEPTH=0
_GB_INNER=()
_GB_INNER_D=()
_GB_INNER_DIR=()
_GB_INNER_DIR_OK=()

# _queue_inner TEXT: record inner text TEXT with the directory state of THIS point in the command,
# so a later `cd` of the outer command cannot change which files the inner commit is judged on.
_queue_inner() {
    _GB_INNER+=("$1")
    _GB_INNER_D+=("$((_GB_DEPTH + 1))")
    _GB_INNER_DIR+=("$_GB_DIR")
    _GB_INNER_DIR_OK+=("$_GB_DIR_OK")
}

# _shell_c_operand AT: sets _GB_OPERAND to the -c command string of a shell whose options start at
# word AT, or '' when it has none. Walks the options like bash: a cluster holding `c` marks -c;
# `o`/`O` (also `+o`) and --rcfile/--init-file take the NEXT word as a value, so
# `bash -o pipefail -c '...'` and `bash -co pipefail '...'` are read. The first plain word ends
# the options (a script name: `bash script.sh -c git` has no inner command).
_shell_c_operand() {
    local n="${#_CMD_WORDS[@]}" j w need=0 seen_c=0
    _GB_OPERAND=''
    for ((j = $1; j < n; j++)); do
        w="${_CMD_WORDS[j]}"
        if ((need > 0)); then need=$((need - 1)); continue; fi
        if [[ "$w" == --rcfile || "$w" == --init-file ]]; then need=1; continue; fi
        if [[ "$w" == -- || "$w" == --* ]]; then continue; fi
        if [[ "$w" == [-+]?* ]]; then
            [[ "$w" == -*c* ]] && seen_c=1
            [[ "$w" == [-+]*[oO]* ]] && need=1
            continue
        fi
        ((seen_c)) && _GB_OPERAND="$w"
        return 0
    done
}

# _queue_inner_shell: record the inner text of the FIRST shell wrapper in the words of this
# command. Only the first: a later `eval`/`sh -c` word is an argument of the first, whose text is
# scanned in turn, so queueing each one repeats work exponentially (`eval eval eval ...`).
_queue_inner_shell() {
    local n="${#_CMD_WORDS[@]}" i w
    for ((i = 0; i < n; i++)); do
        w="${_CMD_WORDS[i]}"
        case "${w##*/}" in
            eval)
                _queue_inner "${_CMD_WORDS[*]:i+1}"
                return 0 ;;
            sh | bash | zsh | dash | ksh)
                _shell_c_operand $((i + 1))
                if [[ -n "$_GB_OPERAND" ]]; then
                    _queue_inner "$_GB_OPERAND"
                    return 0
                fi ;;
        esac
    done
}

# _scan_words: callback for _for_each_command, run on the words of ONE simple command. Words come
# from the shared tokenizer, so quotes are already removed (`"--no-verify"` is `--no-verify`) and
# a quoted commit message stays one word that can never equal a flag. THE single option parse of
# the guard: it skips the values of value-taking options, stops at `--` (pathspecs follow), flags
# bypass options, and records every message source of a commit (-m/--message, -F/--file, in every
# spelling git accepts: abbreviations, clusters, attached values).
_scan_words() {
    local i w name c kind nextw git_at=-1 sub="" skip_at=-1 value_next=0 sub_at=-1 gitdir=''
    _VO_LONG=''
    _VO_SHORT=''
    _MA_KIND=()
    _MA_VAL=()
    _queue_inner_shell
    _bind_openers
    for ((i = 0; i < ${#_CMD_WORDS[@]}; i++)); do
        w="${_CMD_WORDS[i]}"
        [[ "$w" == '|'* || ( "$w" == '<'* && "$w" != '<<'* ) ]] && _GB_TOK_REDIR=1
        # `-c core.hooksPath=/dev/null` disables every hook without any --no-verify; it is the
        # VALUE of `-c`, so it is checked before values are skipped.
        [[ "${w,,}" == *hookspath=* ]] && block "core.hooksPath override"
        # The word after a value-taking option is its VALUE (`-m "--no-verify"` is a message).
        if ((value_next)); then value_next=0; continue; fi
        [[ "$w" == GATE_CHANGE_OK=* ]] && block "GATE_CHANGE_OK="
        if ((git_at < 0)); then
            [[ "$w" == SKIP=* && $skip_at -lt 0 ]] && skip_at=$i
            if [[ "$w" == git || "$w" == */git ]]; then
                git_at=$i
                ((skip_at >= 0)) && block "SKIP= before git"
            fi
            continue
        fi
        if [[ -z "$sub" ]]; then
            # git's own global options sit between `git` and the subcommand.
            case "$w" in
                -C)
                    # Repeated -C compose in order; an absolute one resets.
                    c="${_CMD_WORDS[i + 1]:-}"
                    if [[ "$c" == /* || -z "$gitdir" ]]; then gitdir="$c"; elif [[ -n "$c" ]]; then gitdir="$gitdir/$c"; fi
                    value_next=1 ;;
                -c | --git-dir | --work-tree | --namespace | --super-prefix | --config-env) value_next=1 ;;
                commit | push | merge) sub="$w"; sub_at=$i; _set_value_options "$w" ;;
            esac
            continue
        fi
        [[ "$w" == -- ]] && break
        nextw="${_CMD_WORDS[i + 1]:-}"
        kind=''
        if [[ "$w" == --* ]]; then
            name="${w%%=*}"
            # git accepts any unambiguous abbreviation; `--no-veri` is the shortest unique one.
            [[ "--no-verify" == "$name"* && ${#name} -ge 9 ]] && block "--no-verify on git $sub"
            if [[ "--message" == "$name"* && ${#name} -ge 3 ]]; then kind=m
            elif [[ "--file" == "$name"* && ${#name} -ge 5 ]]; then kind=f
            fi
            if [[ -n "$kind" ]]; then
                if [[ "$w" == *=* ]]; then _record_msg "$kind" "${w#*=}"; else _record_msg "$kind" "$nextw"; value_next=1; fi
            elif [[ "$w" != *=* && "$_VO_LONG" == *" $w "* ]]; then
                value_next=1
            fi
        elif [[ "$w" == -[a-zA-Z]* ]]; then
            _cluster_parse "$sub" "$w"
            [[ "$_CL_LETTER" == m ]] && kind=m
            [[ "$_CL_LETTER" == F ]] && kind=f
            if [[ -n "$_CL_ATTACHED" ]]; then
                [[ -n "$kind" ]] && _record_msg "$kind" "$_CL_ATTACHED"
            elif [[ -n "$_CL_LETTER" ]]; then
                [[ -n "$kind" ]] && _record_msg "$kind" "$nextw"
                value_next=1
            fi
        fi
    done
    _GB_SUB_AT=-1
    [[ "$sub" == commit ]] && _GB_SUB_AT=$sub_at
    _note_cd
    # Located here, not by the shared matcher, so `env X=1 git commit`, `command git commit` and
    # `sudo git commit` are scanned too.
    if [[ "$sub" == commit ]]; then
        COMMIT_COMMAND_GIT_DIR="$gitdir"
        _scan_commit_message
    fi
    return 0
}

block_desync() {
    {
        echo "BLOCKED: this command contains quoting the guard cannot read reliably, so it cannot"
        echo "rule out a hidden git commit with a bypass token (--no-verify, SKIP=, gate-change-ok)."
        echo
        echo "Remove the unusual quoting (a \$'...' string with an escaped quote, an apostrophe in a"
        echo "# comment, an unterminated quote, a heredoc delimiter that is unterminated or escaped, a"
        echo "script run in a substitution that holds a separator byte) or split the command, then"
        echo "re-run it. Bypassing a gate is OWNER-ONLY: the owner runs it with the '!' prefix, which"
        echo "skips this hook:"
        echo
        echo "  ! <command>"
    } >&2
    exit 2
}

block_stdin() {
    {
        echo "BLOCKED: cannot read the commit message this git commit takes from stdin: $1"
        echo
        echo "The guard must read the message to check it for a gate-change-ok: line. The only stdin"
        echo "source it can read is a plain <<TAG or <<-TAG heredoc attached to this commit. A"
        echo "here-string, a pipeline, a < redirect or process substitution cannot be read, since the"
        echo "text can be transformed on the way in. Write the message to a file and pass"
        echo "-F <absolute file> instead, then re-run the SAME commit."
    } >&2
    exit 2
}

# The raw-text pass over the command: ONE quote-aware scanner, never a regex over the string.
# It tracks single quotes, double quotes (with backslash escapes), backslash escapes and `#`
# comments across lines, and only outside quotes does it see the heredoc openers (`<<TAG`,
# `<<-TAG`, `<<'TAG'`), the here-string `<<<`, `<(`, a bare `<` and a single `|`. A quoted
# `'<<FAKE'` is therefore not an opener, which the shared _strip_heredoc_bodies (a plain awk
# regex used by other guards too) gets wrong. Modes:
#   skel    the command with the heredoc BODY lines removed (openers stay), for tokenizing
#   bodies  every heredoc body in opener order, each ended by a \036 byte
#   ords    per opener, the ordinal of the simple command it belongs to, counted with the
#           tokenizer's own rule (every unquoted ; & | and newline starts a new command)
#   litskel like skel, but only the bodies of quoted-delimiter (literal) heredocs are removed
#   chunks  how many simple commands the tokenizer must find (same rule, trailing blanks ignored)
#   flags   which of pipe herestr procsub redirect occur outside quotes, plus openquote when a
#           quote is still open at end of input
# `$'...'` (ANSI-C: backslash escapes, only an unescaped ' ends it) and `$"..."` are understood.
read -r -d '' _HD_AWK <<'AWK'
BEGIN { sq = "'"; dq = "\""; q = ""; n = 0; total = 0; cmd = 0; pend = 0; endcmd = 0; pd = 0; cont = 0; baddelim = 0 }
function scan(line,    i, c, nx, j, c2, k, e, quoted, tag, len, cl, body) {
    len = length(line)
    for (i = 1; i <= len; i++) {
        c = substr(line, i, 1)
        if (q != "") {
            if (q == "A") { if (c == "\\") i++; else if (c == sq) q = "" }
            else if (c == q) q = ""
            else if (q == dq && c == "\\") i++
            continue
        }
        if (c == "$") {
            nx = substr(line, i + 1, 1)
            if (nx == sq) { q = "A"; i++; continue }
            if (nx == dq) { q = dq; i++; continue }
            if (nx == "(") { pd++; i++; continue }
        }
        if (c == "\\") { if (i == len) cont = 1; i++; continue }
        # Mirror of the tokenizer's `)` rule (#1177, #1187): an unquoted `)` is a boundary unless it
        # closes a `$(` opened since the last boundary. A boundary inside `$(..)` resets the depth, so
        # in `b=$(a | c)` the `|` counts AND the closing `)` counts, exactly as the tokenizer cuts it.
        if (c == "(" && pd > 0) { pd++; continue }
        if (c == ")") { if (pd > 0) pd-- ; else cmd++; continue }
        if (c == sq || c == dq) { q = c; continue }
        if (c == "#" && (i == 1 || substr(line, i - 1, 1) ~ /[ \t;&|(]/)) {
            # A comment holds no openers and, like the shared tokenizer, no command boundaries.
            return
        }
        # `>&2`, `<&3`, `&>f` are redirections, not a background `&` (tokenizer rule, #1166, #1187)
        if (c == "&" && (substr(line, i - 1, 1) ~ /[<>]/ || substr(line, i + 1, 1) == ">")) continue
        if (c == ";" || c == "&") { cmd++; pd = 0; continue }
        if (c == "|") { pd = 0; if (substr(line, i + 1, 1) == "|") { i++; cmd += 2 } else { pipe = 1; cmd++ } continue }
        if (c != "<") continue
        if (substr(line, i, 3) == "<<<") { herestr = 1; i += 2; continue }
        if (substr(line, i, 2) == "<<") {
            j = i + 2
            if (substr(line, j, 1) == "-") j++
            while (substr(line, j, 1) ~ /[ \t]/) j++
            # The delimiter word as bash reads it: quotes and backslashes are removed, and any of
            # them makes the heredoc LITERAL (`<<\EOF`, `<<E"OF"`, `<<'E'OF`, not just `<<'EOF'`).
            k = j; tag = ""; quoted = 0
            while (k <= length(line)) {
                c2 = substr(line, k, 1)
                if (c2 == "$" && substr(line, k + 1, 1) == sq) {
                    # ANSI-C `$'EOF'`: bash reads the delimiter as EOF. Escapes inside it are decoded
                    # (\x4f, \n) and are not read here, so a backslash or a missing close fails closed.
                    e = index(substr(line, k + 2), sq)
                    if (e == 0) { baddelim = 1; k = length(line) + 1 }
                    else {
                        body = substr(line, k + 2, e - 1)
                        if (index(body, "\\") > 0) baddelim = 1
                        tag = tag body; k += e + 2
                    }
                    quoted = 1
                } else if (c2 == "$" && substr(line, k + 1, 1) == dq) {
                    k++   # locale string `$"EOF"`: the dq branch reads the rest
                } else if (c2 == dq) {
                    # inside "..." bash decodes \" \\ \` \$ before the delimiter is compared
                    cl = 0
                    for (k++; k <= length(line); k++) {
                        c2 = substr(line, k, 1)
                        if (c2 == "\\" && substr(line, k + 1, 1) ~ /["\\`$]/) { tag = tag substr(line, k + 1, 1); k++ }
                        else if (c2 == dq) { cl = 1; break }
                        else tag = tag c2
                    }
                    if (!cl) baddelim = 1   # unterminated: the rest of the command is not readable
                    k++; quoted = 1
                } else if (c2 == sq) {
                    e = index(substr(line, k + 1), c2)
                    if (e == 0) { baddelim = 1; tag = tag substr(line, k + 1); k = length(line) + 1 }
                    else { tag = tag substr(line, k + 1, e - 1); k += e + 1 }
                    quoted = 1
                } else if (c2 == "\\") { tag = tag substr(line, k + 1, 1); k += 2; quoted = 1 }
                else if (c2 ~ /[ \t<>|&;()]/) break
                else { tag = tag c2; k++ }
            }
            i = k - 1
            n++; total++; tags[n] = tag; tq[n] = quoted
            if (mode == "ords") print cmd
            continue
        }
        if (substr(line, i + 1, 1) == "(") procsub = 1; else redirect = 1
    }
}
{
    if (n > 0) {
        t = $0; sub(/^\t+/, "", t)
        # litskel keeps a literal heredoc's terminator, so its opener still closes (an emptied heredoc)
        if (t == tags[1]) { if (mode == "bodies") printf "\036"; if (mode == "litskel" && tq[1]) print; for (i = 1; i < n; i++) { tags[i] = tags[i + 1]; tq[i] = tq[i + 1] } n-- }
        else if (mode == "bodies") print
        # an unquoted body keeps its text, behind a \002 mark: _SUBST_AWK reads it with heredoc rules
        else if (mode == "litskel" && !tq[1]) print "\002" $0
        next
    }
    if (mode == "skel" || mode == "litskel") print
    # A newline is a command boundary only outside quotes and not after a `\` line continuation
    # (the tokenizer removes it, #1177): a multi-line "..." or `cmd \` + newline is ONE command.
    if (pend && q == "" && !cont) { cmd++; pd = 0 }
    cont = 0
    pend = 1
    scan($0)
    if ($0 != "") endcmd = cmd
}
END {
    if (mode == "chunks") print endcmd + 1
    if (mode == "bodies") for (; n > 0; n--) printf "\036"
    if (mode == "flags") print (pipe ? "pipe " : "") (herestr ? "herestr " : "") (procsub ? "procsub " : "") (redirect ? "redirect " : "") (baddelim ? "baddelim " : "") (q != "" ? "openquote" : "")
}
AWK

# _hd_scan MODE: run the scanner above over the raw command.
_hd_scan() {
    printf '%s\n' "$_GB_RAW" | awk -v mode="$1" "$_HD_AWK"
}

# _stdin_has_gate_line FIRST LAST: the commit being scanned reads its message from stdin
# (recognised by the one option parse, so every spelling counts), and its own heredocs are
# numbers FIRST..LAST of the command. FAIL CLOSED: the only accepted source is a plain `<<TAG` /
# `<<-TAG` heredoc opened by THAT command's words. A here-string, a pipeline, `< file`, process
# substitution anywhere in the command (judged by the quote-aware scanner, so `grep 'a|b'` does
# not count), or no heredoc of its own is refused via block_stdin: a plain-text scan of a
# pipeline upstream cannot see a marker built by printf escapes, base64, sed or cat. Heredocs of
# other commands, on the same line or not, are never read. main() cross-checks the scanner's
# opener count against the tokenizer's and refuses on a disagreement.
_stdin_has_gate_line() {
    local first="$1" last="$2" flags k
    local -a bodies
    _GB_STDIN_SEEN=1
    flags="$(_hd_scan flags)"
    [[ "$flags" == *herestr* ]] && block_stdin "here-string"
    [[ "$flags" == *pipe* ]] && block_stdin "pipeline"
    [[ "$flags" == *procsub* ]] && block_stdin "process substitution"
    [[ "$flags" == *redirect* ]] && block_stdin "redirect"
    [[ "$flags" == *openquote* ]] && block_stdin "a quote is left open at the end of the command"
    ((last >= first)) || block_stdin "no heredoc attached to this commit"
    mapfile -d $'\036' -t bodies < <(_hd_scan bodies)
    ((last < ${#bodies[@]})) || block_stdin "cannot match the heredoc to this commit"
    for ((k = first; k <= last; k++)); do
        _msg_has_gate_line "${bodies[k]}" && return 0
    done
    return 1
}

# _scan_commit_message: the message sources of THIS commit, as recorded by the single option parse
# in _scan_words (_MA_KIND/_MA_VAL), are free of a `gate-change-ok:` line.
_scan_commit_message() {
    local k kind v
    for ((k = 0; k < ${#_MA_KIND[@]}; k++)); do
        kind="${_MA_KIND[k]}"
        v="${_MA_VAL[k]}"
        if [[ "$kind" == m ]]; then
            _msg_has_gate_line "$v" && block "gate-change-ok: line in a commit message"
        elif [[ "$v" == - ]]; then
            _stdin_has_gate_line "$_CMD_HD_FIRST" "$_CMD_HD_LAST" && block "gate-change-ok: line in a commit message"
        elif [[ "$v" == /* ]]; then
            _file_has_gate_line "$v" && block "gate-change-ok: line in commit message file $v"
        else
            _has_expansion "$v" && block_unresolved "$v"
            _commit_file_path "$v" || block_unresolved "$v"
            [[ -f "$_GB_FILE" && -r "$_GB_FILE" ]] || block_unresolved "$v ($_GB_FILE is not a readable file)"
            _file_has_gate_line "$_GB_FILE" && block "gate-change-ok: line in commit message file $_GB_FILE"
        fi
    done
    return 0
}

# _mentions_git TEXT: TEXT holds `git`, as a whole word in the raw text OR as a word the shared
# tokenizer reads (it removes quotes, so `g""it` is `git` there and invisible to a raw regex).
_mentions_git() {
    local w
    printf '%s' "$1" | grep -qE '(^|[^[:alnum:]_])git([^[:alnum:]_]|$)' && return 0
    _tokenize_segment "$1" split
    for w in "${_SEGMENT_WORDS[@]:-}"; do
        [[ "$w" == git || "$w" == */git ]] && return 0
    done
    return 1
}

# _scan_text TEXT: the full scan of one command line (the outer command, or an inner shell text).
_scan_text() {
    local dir0="$_GB_DIR" dir_ok0="$_GB_DIR_OK"   # where this text starts, for its substitutions
    _GB_CD_SEEN=0
    _GB_RAW="$1"
    _GB_CMD_SEQ=0
    _GB_HD_BOUND=0
    _GB_BIND_BAD=0
    _GB_TOK_REDIR=0
    _GB_STDIN_SEEN=0
    mapfile -t _GB_HD_ORD < <(_hd_scan ords)
    _for_each_command "$(_hd_scan skel)" _scan_words
    # The scanner (bash-faithful quoting) and the tokenizer (shared, no ANSI-C or comment rules)
    # split the command independently. If a commit read stdin and they disagree about where a
    # heredoc belongs, or the tokenizer saw a redirect/pipe word the scanner did not, refuse.
    if ((_GB_STDIN_SEEN)) && { ((_GB_BIND_BAD)) || ((_GB_TOK_REDIR)) || ((_GB_HD_BOUND != ${#_GB_HD_ORD[@]})); }; then
        block_stdin "the raw scan and the tokenizer disagree on where the heredocs belong"
    fi
    # Backstop for everything else: a quote the tokenizer misreads (`$'it\\'s'`, an apostrophe in a
    # comment) can hide a whole `git commit --no-verify` from it. When the two views split the
    # command into a different number of commands, or a quote is left open, and the text mentions
    # git, refuse rather than trust a scan that may have missed it.
    # A heredoc delimiter whose quote never closes, or `$'..'` with an escape, is read the same way.
    local flags
    flags="$(_hd_scan flags)"
    if [[ "$(_hd_scan chunks)" != "$_GB_CMD_SEQ" || "$flags" == *openquote* || "$flags" == *baddelim* ]] \
        && _mentions_git "$_GB_RAW"; then # same raw+tokenized view as the expansion refusal
        block_desync
    fi
    _scan_substitutions "$dir0" "$dir_ok0" "$_GB_CD_SEEN"
}

# Command substitutions (#1187). The tokenizer keeps `$(git commit --no-verify)` inside ONE word of
# the command that holds it, so its commit was never read; the chunk-count backstop blocked it only
# by accident (the substitution's closing `)` made the two views disagree). With that miscount fixed,
# the root fix is to scan each `$(..)` / backtick body as a command line of its own, expansions and
# all (it runs in the same shell, so `"$p"` is no more opaque than in the outer text). Bodies come
# from one quote-aware awk pass (single quotes hide them, double quotes do not, comments are
# skipped) and each is strictly shorter than its text, so the recursion ends. Over-reads only.
read -r -d '' _SUBST_AWK <<'AWK'
BEGIN { RS = "\001"; sq = "'"; dq = "\""; bt = "`" }
# One quote-aware pass with a stack of open contexts: T top level, P `$(` or `(`, B backtick,
# D double quotes, S single quotes, A ANSI-C `$'..'`. Only OUTERMOST substitutions are emitted;
# a nested one is found when its parent's body is scanned in turn.
function unesc(b,    o, k, ch, nx) {
    # one level of backtick escaping: \` \\ \$ lose their backslash
    o = ""
    for (k = 1; k <= length(b); k++) {
        ch = substr(b, k, 1); nx = substr(b, k + 1, 1)
        if (ch == "\\" && (nx == "`" || nx == "\\" || nx == "$")) { o = o nx; k++ }
        else o = o ch
    }
    return o
}
function unmark(b) { gsub(/\002/, "", b); return b }   # the unquoted-heredoc line mark of litskel
function open(t, at) {
    st[++sp] = t
    if ((t == "P" || t == "B") && capsp == 0 && at) {
        capty = t; capsp = sp; start = at
        out = out substr(s, outpos, at - outpos); outpos = at
    }
}
function close_top(i) {
    if (sp == capsp) {
        if (mode == "bodies") printf "%s\036", unmark(capty == "B" ? unesc(substr(s, start, i - start)) : substr(s, start, i - start))
        else { out = out "x"; outpos = i }
        capsp = 0
    }
    sp--
}
{
    s = $0; len = length(s); sp = 1; st[1] = "T"; capsp = 0; out = ""; outpos = 1; hd = 0; hdsp = 0
    for (i = 1; i <= len; i++) {
        c = substr(s, i, 1); top = st[sp]
        if (c == "\n") hd = 0
        # \002 marks a line of an unquoted heredoc body: only \, $( and backticks are special there,
        # so an apostrophe, a double quote, a # or a ) is plain text until the line ends
        if (c == "\002") { hd = 1; hdsp = sp; continue }
        if (top == "S") { if (c == sq) sp--; continue }
        if (top == "A") { if (c == "\\") i++; else if (c == sq) sp--; continue }
        if (c == "\\") { i++; continue }
        if (hd && sp == hdsp) {
            if (c == "$" && substr(s, i + 1, 1) == "(") { i++; open("P", i + 1) }
            else if (c == bt) { if (top == "B") close_top(i); else open("B", i + 1) }
            continue
        }
        if (top == "D") {
            if (c == dq) sp--
            else if (c == "$" && substr(s, i + 1, 1) == "(") { i++; open("P", i + 1) }
            else if (c == bt) open("B", i + 1)
            continue
        }
        if (c == sq) { open("S", 0); continue }
        if (c == dq) { open("D", 0); continue }
        if (c == "#" && (i == 1 || substr(s, i - 1, 1) ~ /[ \t\n;&|(]/)) {
            while (i < len && substr(s, i + 1, 1) != "\n") i++
            continue
        }
        if (c == "$" && substr(s, i + 1, 1) == sq) { i++; open("A", 0); continue }
        if (c == "$" && substr(s, i + 1, 1) == "(") { i++; open("P", i + 1); continue }
        if (c == bt) { if (top == "B") close_top(i); else open("B", i + 1); continue }
        if ((c == "<" || c == ">") && substr(s, i + 1, 1) == "(") { i++; open("P", i + 1); continue }   # <(..) >(..)
        if (c == "(" && top != "T") { open("P", 0); continue }
        if (c == ")" && top == "P") close_top(i)
    }
    if (mode == "bodies") { if (capsp > 0) printf "%s\036", unmark(capty == "B" ? unesc(substr(s, start)) : substr(s, start)) }
    else if (capsp == 0 && sp == 1) printf "%s", unmark(out substr(s, outpos))
}
AWK

# _scan_body TEXT: scan one substitution body like the outer command, which includes the scripts it
# runs (`b=$(bash evil.sh)`): commit_expand_script appends their text, a separator byte inside it is
# refused, and a script that names itself again is cut off at _GB_MAX_SCRIPT_DEPTH levels.
_GB_MAX_SCRIPT_DEPTH=4
_GB_SCRIPT_DEPTH=0
_scan_body() {
    local text
    text="$(commit_expand_script "$1")"
    [[ "$text" != *$'\001'* && "$text" != *$'\002'* && "$text" != *$'\036'* ]] || block_desync
    if [[ "$text" != "$1" ]]; then
        ((_GB_SCRIPT_DEPTH < _GB_MAX_SCRIPT_DEPTH)) || block_inner "$1" "runs scripts nested more than $_GB_MAX_SCRIPT_DEPTH levels deep"
        _GB_SCRIPT_DEPTH=$((_GB_SCRIPT_DEPTH + 1))
        _scan_text "$text"
        _GB_SCRIPT_DEPTH=$((_GB_SCRIPT_DEPTH - 1))
    else
        _scan_text "$text"
    fi
}

# _scan_substitutions DIR DIR_OK: scan the bodies of the `$(..)` / backtick substitutions of
# _GB_RAW, in the directory state the text STARTED in (DIR, DIR_OK). A body runs where its
# substitution runs, and after a `cd` in the text that point is not known statically, so DIR_OK
# drops to 0 and a relative `-F` path in a body fails closed. Bodies of literal heredocs are text.
_scan_substitutions() {
    local -a bodies
    local body raw="$_GB_RAW" lit   # _scan_text below overwrites _GB_RAW: keep our own copy
    [[ "$raw" == *'$('* || "$raw" == *'`'* || "$raw" == *'<('* || "$raw" == *'>('* ]] || return 0
    _mentions_git "$raw" || [[ "$raw" == *.sh* ]] || return 0   # a named script may hold the git
    lit="$(printf '%s\n' "$raw" | awk -v mode=litskel "$_HD_AWK")"
    mapfile -d $'\036' -t bodies < <(printf '%s' "$lit" | awk -v mode=bodies "$_SUBST_AWK")
    # A substitution is a subshell: its `cd` must not move the directory the next body, or the
    # caller, is judged in. _scan_text resets every other global it uses at its own start, and
    # nothing reads them after it returns (the callers' own scans are already done).
    local dir="$1" dir_ok="$2" flat enter_dir="$_GB_DIR" enter_ok="$_GB_DIR_OK"
    ((${3:-1})) && dir_ok=0   # the walk of this text saw a directory change (dequoted words)
    # The outer text again with every outermost body replaced by `x`: the tokenizer closes a
    # double quote at a quote NESTED in `"$(echo ")")"`, so it misreads what follows a substitution
    # (`git commit -m "$(echo ")")" --no-verify`). Only when the stack came out balanced.
    # From `lit` like the bodies: an apostrophe in a literal heredoc body must not unbalance it.
    flat="$(printf '%s' "$lit" | awk -v mode=flat "$_SUBST_AWK")"
    for body in ${bodies[@]+"${bodies[@]}"}; do
        _GB_DIR="$dir" _GB_DIR_OK="$dir_ok"
        _scan_body "$body"
    done
    _GB_DIR="$dir" _GB_DIR_OK="$dir_ok"
    if [[ -n "$flat" && "$flat" != "${lit//$'\002'/}" ]]; then
        _GB_DIR="$1" _GB_DIR_OK="$2"
        _scan_text "$flat"
    fi
    _GB_DIR="$enter_dir" _GB_DIR_OK="$enter_ok"
}

block_inner() {
    {
        echo "BLOCKED: cannot read the shell text this command runs (sh -c, bash -c, eval): $1"
        echo
        echo "The guard reads the inner text statically and never evaluates it. This one mentions git"
        echo "but $2, so a hidden bypass token (--no-verify, SKIP=, GATE_CHANGE_OK=) cannot be ruled"
        echo "out. Bypassing a gate is OWNER-ONLY. Write the git command out literally, or the owner"
        echo "runs it with the '!' prefix, which skips this hook:"
        echo
        echo "  ! <command>"
    } >&2
    exit 2
}

# _scan_inner_texts: scan every recorded inner shell text (the queue grows while it is read, so
# nested wrappers are reached). FAIL CLOSED: an inner text that mentions git and carries an
# expansion ($x, $(...), backticks) cannot be unquoted statically, and one past the depth bound
# is not read at all.
# ponytail: any `$` or backtick in a git-mentioning inner text refuses, even a harmless
# "$msg"; relax only if that shows up as a real nuisance.
_scan_inner_texts() {
    local k=0 inner
    while ((k < ${#_GB_INNER[@]})); do
        inner="${_GB_INNER[k]}"
        _GB_DEPTH="${_GB_INNER_D[k]}"
        # Each entry is judged in the directory state it was queued with; its own `cd`s change
        # only that copy, since the next entry restores its own.
        _GB_DIR="${_GB_INNER_DIR[k]}"
        _GB_DIR_OK="${_GB_INNER_DIR_OK[k]}"
        k=$((k + 1))
        if _mentions_git "$inner"; then
            ((_GB_DEPTH <= _GB_MAX_DEPTH)) || block_inner "$inner" "is nested more than $_GB_MAX_DEPTH shells deep"
            [[ "$inner" != *[\$\`]* ]] || block_inner "$inner" "carries a shell expansion"
        elif ((_GB_DEPTH > _GB_MAX_DEPTH)); then
            continue # no git here and too deep to read: skipping bounds the work of a harmless chain
        fi
        _scan_text "$inner"
    done
}

main() {
    local payload command

    payload="$(cat)"
    [[ "$(printf '%s' "$payload" | jq -r '.tool_name // empty' 2>/dev/null)" == "Bash" ]] || exit 0
    command="$(printf '%s' "$payload" | jq -r '.tool_input.command // empty' 2>/dev/null)"
    [[ -n "$command" ]] || exit 0
    _GB_CWD="$(printf '%s' "$payload" | jq -r '.cwd // empty' 2>/dev/null)"
    # \001, \002 and \036 are the record, heredoc-line and body marks of the awk passes: a command carrying one
    # could split a body and hide an option from its commit. No real command line holds either.
    [[ "$command" != *$'\001'* && "$command" != *$'\002'* && "$command" != *$'\036'* ]] || block_desync

    # A `bash|sh <file>.sh` command runs its commits out of sight: append the script's text.
    command="$(commit_expand_script "$command" "$_GB_CWD")"
    # An unreadable script (\036 mark) gets its own message; a record or heredoc mark inside the
    # script text is a quoting desync.
    commit_block_unresolved_script "$command"
    [[ "$command" != *$'\001'* && "$command" != *$'\002'* ]] || block_desync
    _GB_DIR="$_GB_CWD"
    _GB_DIR_OK=1
    _scan_text "$command"
    _scan_inner_texts
    exit 0
}

main "$@"
