#!/bin/bash
# Shared matcher: "does this Bash command invoke `git commit`?" — extracted from
# commit_title_length_guard.sh, commit_body_wrap.sh and commit_secret_guard.sh (dotfiles-linux-dev#324)
# so the three guards share ONE detection rule instead of drifting apart the way the same shape
# already has three times in this repo (#272, #293, #315).
#
# The old per-hook rule was a single anchored regex:
#
#     ^[[:space:]]*(rtk[[:space:]]+)?git[[:space:]]+commit([[:space:]]|$)
#
# It recognised exactly two shapes, and MISSED four that this repo uses every day. Each miss
# meant all three guards silently no-opped — the failure #324 was filed for:
#
#   1. `rtk proxy git commit` — the raw escape hatch documented in RTK.md ("execute raw command
#      without filtering").
#   2. A commit chained after `&&` / `;` / `|` / `||`. The `^` anchor only looked at the START of
#      the whole command string, so the everyday `git add -A && git commit ...` walked past.
#   3. An absolute path: `/usr/bin/git commit`. The global CLAUDE.md and the `dev-loop` skill both
#      mandate `/usr/bin/git` in the places where the rtk proxy must be bypassed, so this is not a
#      hypothetical spelling — it is the house style for exactly the commands most worth guarding.
#   4. Git's global flags between the binary and the subcommand: `git -C <path> commit`. Also
#      house style, since `cd <dir> &&` is discouraged (global CLAUDE.md, "Avoid `cd &&`").
#
# 3 and 4 compose into `/usr/bin/git -C "$dir" commit -F msg`, which is how commits are actually
# written here — measured on this very repo while landing #324.
#
# Parsing tokens rather than matching one regex is what makes 3 and 4 expressible at all; the
# regex would have needed a fifth and sixth alternation branch each time a new spelling appeared,
# which is the drift this file exists to stop.
#
# The per-segment anchor is preserved (dotfiles-linux-dev#324 is explicit that losing it turns the guard
# into a false-positive machine): the binary must be the FIRST token of its segment, so a mere
# *mention* of "git commit" inside another argument (e.g. --body "run git commit first") never
# matches — it never begins a segment. Token-walking also makes `git commit-graph` a clean miss,
# where the regex needed an explicit trailing-boundary group to exclude it.
#
# ponytail: the split on &&/||/;/| is a regex over the raw string, not a real shell parse — same
# class of heuristic every guard in this repo already uses (see commit_secret_guard.sh's header).
# A chain operator that happens to appear literally inside a quoted argument can still confuse it;
# upgrade to real argv/AST parsing only if that ever produces a real false positive or miss.

set -u

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    echo "commit_command_matcher.sh is meant to be sourced, not executed." >&2
    exit 1
fi

# Git global flags that take their value as a SEPARATE token, so the value must be skipped too
# before the subcommand can be read (`git -C /path commit` → skip `-C` *and* `/path`). The
# `--flag=value` spellings carry their value in one token and need no entry here.
_GIT_VALUE_FLAGS=' -C -c --git-dir --work-tree --namespace --exec-path --super-prefix '

# Set by a successful match to the directory `git -C <dir>` selected, or empty when the command
# targets the caller's own working directory. Callers that run git commands of their own MUST
# honour it, or they inspect a different repository than the one being committed to — see the
# "effective directory" note in the header.
# shellcheck disable=SC2034  # consumed by the hooks that source this file, invisible to shellcheck
COMMIT_COMMAND_GIT_DIR=""
# shellcheck disable=SC2034  # see COMMIT_COMMAND_GIT_DIR_UNRESOLVED in command_has_git_commit
COMMIT_COMMAND_GIT_DIR_UNRESOLVED=0

# _ccm_wflags
# Sets `_CCM_WF`, the flag word kept per token in `_SEGMENT_QLEAD` (read from the tokenizer's locals):
# bit 1 the first character was quoted or escaped, bit 2 the shell would expand something in it (an
# unquoted `$` / backtick / glob / brace, or `$` / backtick inside double quotes), bit 4 it opens with
# an UNQUOTED tilde prefix (no quote before its first `/`), so `~/x` is $HOME/x but `'~/x'` is not,
# bit 8 the expansion is UNQUOTED (it word-splits, so it may inject options: `git $X commit`).
_ccm_wflags() {
    local pre="${current%%/*}" f=$qlead
    ((wexp)) && f=$((f | 2))
    ((wuq)) && f=$((f | 8))
    if [[ "$current" == '~'* ]] && ((!qlead)) && { ((qfirst < 0)) || ((${#pre} < qfirst)); }; then f=$((f | 4)); fi
    _CCM_WF=$f
}

# _ccm_escaped_at INDEX
# True when the character at INDEX of the tokenizer's `segment` is escaped: an odd run of backslashes
# right before it. `log\&&` is the word `log&` and a lone `&`, not an `&&` (#1179).
_ccm_escaped_at() {
    local j=$1 n=0
    while ((j > 0)) && [[ "${segment:j-1:1}" == "\\" ]]; do n=$((n + 1)); j=$((j - 1)); done
    ((n % 2))
}

# _tokenize_segment SEGMENT
# Split SEGMENT into the global array `_SEGMENT_WORDS`, keeping quoted runs as single tokens so
# `git -C '/tmp/repo with spaces' commit` reads as four words, not six.
#
# ⚠️ Deliberately NOT `eval`/`declare -a` on the raw string. The input is an attacker-adjacent
# command line arriving in a hook payload; evaluating it to read it would execute any `$(...)`
# it contains, in a guard whose entire job is to inspect commands before they run. Only quote
# GROUPING is interpreted here — backslashes, expansions and substitutions stay literal text,
# which is all the matcher needs to find the subcommand and the `-C` value. `read -ra` was the
# first attempt and is wrong: it splits on IFS and ignores quotes entirely.
#
# With a second argument (`split`) the tokenizer also treats an UNQUOTED `;`, `&`, `|` or newline as
# a command boundary and emits `_BOUNDARY` as its own word, so a whole multi-command string (or a
# script body) can be tokenized in one pass with quoted bodies kept intact (#961). Without it the
# behaviour is unchanged: callers pre-split on operators and those characters never reach here.
_BOUNDARY=$'\x1f'
#
# Comments and open quotes (#1147). An UNQUOTED `#` at a word start is a comment to end of line, so
# an apostrophe in `# don't` no longer opens a quote that swallows the next command. A quote still
# open at end of input is a FAIL-CLOSED case: the opening quote is treated as a literal character
# and the rest is tokenized again, so every command after it stays visible to the guards (they
# over-read, never under-read). The shell itself would reject such a command anyway.
_tokenize_segment() {
    local segment="$1" split="${2:-}" nosub="${3:-}" literal="${4:-}" char quote='' current='' started=0 i
    local qpos=0 qcur='' qn=0 prefix_words=() gt=0 prev_gt lt=0 prev_lt soft_keep=() sidx
    local qlead=0 wexp=0 wuq=0 pwexp=0 pwuq=0 ldpos=-1 qfirst=-1 prefix_ql=() curq=0 sd=0 sbt=0 pd=0 spos=0 scur="" sn=0 rtext rn amp amq=0 prev_amq
    _SEGMENT_WORDS=()
    _SEGMENT_SOFT=()
    _SEGMENT_QLEAD=()

    for ((i = 0; i < ${#segment}; i++)); do
        char="${segment:i:1}"
        prev_amq=$amq amq=0 prev_gt=$gt gt=0 prev_lt=$lt lt=0  # gt: this char is an unquoted, unescaped `>` (set in the last branch)
        if [[ "$quote" == A ]]; then
            # $'..': a backslash escapes the next char, only an unescaped ' closes
            if [[ "$char" == "\\" ]]; then i=$((i + 1)); current+="${segment:i:1}"
            elif [[ "$char" == "'" ]]; then quote=''
            else current+="$char"; fi
        elif [[ -n "$quote" ]]; then
            if [[ "$char" == "$quote" ]]; then quote=''
            elif [[ "$char" == "\\" && "$quote" == '"' && "${segment:i+1:1}" == [\\\"\$\`] ]]; then
                i=$((i + 1)); current+="${segment:i:1}"   # POSIX: \ " $ ` are escapable in "..."
            else
                current+="$char"
                [[ "$quote" == '"' && "$char" == [\$\`] ]] && wexp=1
            fi
        elif [[ "$char" == "\\" && "${segment:i+1:1}" == $'\n' ]]; then
            i=$((i + 1))   # a line continuation is removed by the shell: it quotes nothing (#1177)
        elif [[ "$char" == "\\" ]]; then
            ((started)) || qlead=1
            started=1 curq=1
            ((qfirst < 0)) && qfirst=${#current}
            i=$((i + 1))
            [[ "${segment:i:1}" == $'\n' ]] || current+="${segment:i:1}"
        elif [[ "$char" == "'" || "$char" == '"' ]]; then
            quote="$char"
            # `$'..'` is ANSI-C quoting, no expansion: the `$` just set the flags, so give them back
            # Only a `$` the unquoted branch below appended opens it: an escaped `\$` is literal text
            if [[ "$char" == "'" && "$current" == *'$' ]] && ((ldpos == ${#current} - 1)); then
                quote=A; current="${current%?}" wexp=$pwexp wuq=$pwuq
            fi
            [[ -z "$current" ]] && qlead=1
            ((qfirst < 0)) && qfirst=${#current}
            qpos=$i qcur="$current" qn=${#_SEGMENT_WORDS[@]}
            started=1 curq=1
        elif [[ "$char" == '#' ]] && ((!started)); then
            while ((i + 1 < ${#segment})) && [[ "${segment:i+1:1}" != $'\n' ]]; do i=$((i + 1)); done
        elif [[ -n "$split" && "$char" == '&' ]] \
             && { ((prev_gt || prev_lt)) || [[ "${segment:i+1:1}" == '>' ]]; }; then
            # `>&2`, `<&3` and `&>f` are redirections, not a background `&` (#1166): keep the word whole
            current+="$char"
            started=1 amq=1
        elif [[ -n "$split" && ( "$char" == [\;\&\|] || "$char" == $'\n' ) ]]; then
            ((started)) && { _ccm_wflags; _SEGMENT_WORDS+=("$current"); _SEGMENT_QLEAD+=("$_CCM_WF"); current=''; started=0; qlead=0; curq=0 wexp=0 wuq=0 ldpos=-1 qfirst=-1; }
            sd=0 sbt=0 pd=0   # a boundary ends any `$(` tracking: what follows is a command again
            # A `|` right after an unquoted, unescaped `>` is the clobber redirect `>|`, not a pipe
            # (#1158). It still cuts here, as it always did; where it cut is kept out of band (word
            # index of the boundary) so _for_each_command can put the command back together. The
            # flag, not the word text: a quoted `'a>'|x` is a real pipe.
            [[ "$char" == '|' ]] && ((prev_gt)) && _SEGMENT_SOFT+=("${#_SEGMENT_WORDS[@]}")
            _SEGMENT_WORDS+=("$_BOUNDARY")
            # The boundary's own flag word (#1179): 32 a single `|`, 256 a `|` of `||`, 64 a lone `&`, 128 a
            # `&` of `&&`, 0 any other. A pipe or a background job runs its left side in a subshell, and
            # `&&` / `||` make the right side conditional, so a `cd` next to one is not a plain move.
            if [[ "$char" == '|' ]]; then
                if [[ "${segment:i+1:1}" == '|' ]] || { ((i > 0)) && [[ "${segment:i-1:1}" == '|' ]] && ! _ccm_escaped_at $((i - 1)); }; then _SEGMENT_QLEAD+=(256)
                else _SEGMENT_QLEAD+=(32); fi
            elif [[ "$char" == '&' ]]; then
                if [[ "${segment:i+1:1}" == '&' ]] || { ((i > 0)) && [[ "${segment:i-1:1}" == '&' ]] && ! _ccm_escaped_at $((i - 1)); }; then _SEGMENT_QLEAD+=(128)
                elif ((i > 0)) && [[ "${segment:i-1:1}" == '|' ]] && ! _ccm_escaped_at $((i - 1)); then _SEGMENT_QLEAD+=(32)   # the & of `|&`
                else _SEGMENT_QLEAD+=(64); fi
            else _SEGMENT_QLEAD+=(0); fi
        elif [[ -n "$split" && "$char" == ')' ]] && ((!sd && !sbt && !pd)); then
            # An unquoted `)` ends a command too (#1177): `(git commit -m x)`, `case x in p) git commit`,
            # `f() { git commit; }`. `;;` is already a boundary run. Segment mode never sees it.
            ((started)) && { _ccm_wflags; _SEGMENT_WORDS+=("$current"); _SEGMENT_QLEAD+=("$_CCM_WF"); current=''; started=0; qlead=0; curq=0 wexp=0 wuq=0 ldpos=-1 qfirst=-1; }
            _SEGMENT_WORDS+=("$_BOUNDARY")
            _SEGMENT_QLEAD+=(16)   # a `)` boundary (#1179): closes a subshell, so a `cd` inside it ends there
        elif [[ -z "$literal" && "$char" == [\<\>] ]] && ((started && !prev_gt && !prev_lt)) \
             && { ((curq)) || [[ ! "$current" =~ ^([0-9]+|\{[A-Za-z_][A-Za-z0-9_]*\})$ ]]; }; then
            # A redirect glued to the word before it (`git>f commit`, #1173): that word ends here, unless
            # it is an unquoted fd prefix (`2>f`, `{fd}>f`). A quoted empty word (`-C ''>f`) is a word of
            # its own, hence `started`, not a non-empty `current`. A trailing `&` belongs to `&>f`.
            amp=''
            if [[ "$char" == '>' ]] && ((prev_amq)); then current="${current%&}"; amp='&'; fi
            if [[ -n "$current" ]] || ((curq)) || [[ -z "$amp" ]]; then
                _ccm_wflags; _SEGMENT_WORDS+=("$current"); _SEGMENT_QLEAD+=("$_CCM_WF")
            fi
            current="$amp$char"; qlead=0; curq=0 wexp=0 wuq=0 ldpos=-1 qfirst=-1
            [[ "$char" == '>' ]] && gt=1
            [[ "$char" == '<' ]] && lt=1
        elif [[ "$char" == [[:space:]] ]] && ((!sd && !sbt)); then
            ((started)) && { _ccm_wflags; _SEGMENT_WORDS+=("$current"); _SEGMENT_QLEAD+=("$_CCM_WF"); current=''; started=0; qlead=0; curq=0 wexp=0 wuq=0 ldpos=-1 qfirst=-1; }
        else
            current+="$char"
            started=1
            if [[ "$char" == [\$\`\*\?\[\{] ]]; then
                pwexp=$wexp pwuq=$wuq wexp=1 wuq=1
                [[ "$char" == '$' ]] && ldpos=$((${#current} - 1))   # where an ANSI-C `$'` would start
            fi
            [[ "$char" == '>' ]] && gt=1
            [[ "$char" == '<' ]] && lt=1
            [[ "$char" == '&' ]] && amq=1
            # an unquoted `$(..)` / `$((..))` keeps its own parens: only a bare `)` is a boundary (#1177)
            if [[ "$char" == '(' ]] && { ((pd)) || [[ "$current" == *'$(' ]]; }; then pd=$((pd + 1))
            elif [[ "$char" == ')' ]] && ((pd)); then pd=$((pd - 1)); fi
            # `$(..)` / backticks in an assignment value (`FOO=$(a b) git commit`, #1173): their blanks
            # do not split the word. Only boundaries still cut inside, so a `;` in there stays a
            # command boundary exactly as before. Unbalanced at the end: fail closed, see below.
            if [[ -z "$nosub" ]]; then
                if ((sd > 0)); then
                    [[ "$char" == '(' ]] && sd=$((sd + 1))
                    [[ "$char" == ')' ]] && sd=$((sd - 1))
                elif ((sbt)); then
                    [[ "$char" == '`' ]] && sbt=0
                elif [[ "$char" == '(' && "$current" == *'$(' && "$current" =~ $_CCM_OPEN_ASSIGN_RE ]]; then
                    sd=1 spos=$((i - 1)) scur="${current%??}" sn=${#_SEGMENT_WORDS[@]}
                elif [[ "$char" == '`' && "$current" =~ $_CCM_OPEN_ASSIGN_RE ]]; then
                    sbt=1 spos=$i scur="${current%?}" sn=${#_SEGMENT_WORDS[@]}
                fi
            fi
        fi
    done

    if [[ -n "$quote" ]] || ((sd > 0 || sbt)); then
        # An open quote, or an unclosed `$(` / backtick (#1173): read the rest again with the opener
        # as plain text, so every command after it stays visible.
        if [[ -n "$quote" ]]; then rtext="$qcur${segment:qpos+1}" rn=$qn
        else rtext="$scur${segment:spos}" rn=$sn nosub=1; fi
        prefix_words=("${_SEGMENT_WORDS[@]:0:rn}")
        prefix_ql=("${_SEGMENT_QLEAD[@]:0:rn}")
        for sidx in ${_SEGMENT_SOFT[@]+"${_SEGMENT_SOFT[@]}"}; do ((sidx < rn)) && soft_keep+=("$sidx"); done
        _tokenize_segment "$rtext" "$split" "$nosub" "$literal"
        _SEGMENT_WORDS=("${prefix_words[@]}" "${_SEGMENT_WORDS[@]}")
        _SEGMENT_QLEAD=("${prefix_ql[@]}" "${_SEGMENT_QLEAD[@]}")
        for sidx in ${_SEGMENT_SOFT[@]+"${_SEGMENT_SOFT[@]}"}; do soft_keep+=("$((sidx + rn))"); done
        _SEGMENT_SOFT=(${soft_keep[@]+"${soft_keep[@]}"})
        return 0
    fi

    ((started)) && { _ccm_wflags; _SEGMENT_WORDS+=("$current"); _SEGMENT_QLEAD+=("$_CCM_WF"); }
    return 0
}

# _redir_len I
# Sets `_CCM_RLEN` to how many words the redirection at `_CMD_WORDS[I]` takes: 1 for `>f` / `2>&1`,
# 2 for a bare operator that eats the next word as its target (`> f`); returns 1 (RLEN 0) when the
# word is no redirection. Over-reading only: a word that merely looks like one counts.
_CCM_REDIR_RE='^([0-9]+|\{[A-Za-z_][A-Za-z0-9_]*\}|&)?(>>|>\||>&|>|<<<|<<-|<<|<&|<>|<)(.*)$'
_CCM_LAZY=0
_CCM_OPEN_ASSIGN_RE='^\(*[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?='   # an assignment, maybe after a subshell `(`
_CCM_ASSIGN_RE='^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?='
_redir_len() {
    local w="${_CMD_WORDS[$1]:-}"
    _CCM_RLEN=0
    # a word whose first character was quoted or escaped (`-C '>d'`) is a value (#1172)
    (("${_CMD_QLEAD[$1]:-0}" & 1)) && return 1
    [[ -n "$w" && "$w" =~ $_CCM_REDIR_RE ]] || return 1
    if [[ -n "${BASH_REMATCH[3]}" ]]; then _CCM_RLEN=1; else _CCM_RLEN=2; fi
}

# Reserved words (and the `(` / `{` / `!` openers) that may stand in front of a command (#1173).
_CCM_RESERVED=' ! if then do else elif while until { ( '

# _ccm_dir_word WORD
# Sets `_CCM_DIRW` to one directory word as bash would see it, BEFORE it is composed under another
# (`env -C /tmp git -C ~/r` runs in $HOME/r, not /tmp/~/r): a leading `~` / `~/` is $HOME, and any
# other leading `~` (`~user`) is prefixed with `$`, so the publish check drops it as unexpanded text.
_ccm_dir_word() {
    local w="$1" fl="${_CMD_QLEAD[$2]:-0}" tilde=0
    _CCM_DIRBAD=0 _CCM_DIRW="$w"
    # the tilde is live only when this IS the whole word (`--chdir=~/x` is not tilde-expanded)
    [[ "${_CMD_WORDS[$2]:-}" == "$w" ]] && ((fl & 4)) && tilde=1
    if ((fl & 2)); then _CCM_DIRBAD=1; return 0; fi   # `"$X"`, `$(..)`, a glob: unknown until bash runs
    ((tilde)) || return 0
    if [[ -n "${HOME:-}" && "$w" == \~ ]]; then _CCM_DIRW="$HOME"
    elif [[ -n "${HOME:-}" && "$w" == \~/* ]]; then _CCM_DIRW="$HOME/${w#\~/}"
    else _CCM_DIRBAD=1; fi   # `~user`, `~+`: not resolvable without asking the system
}

# _ccm_step CUR CUR_BAD
# Applies the directory word just read by _ccm_dir_word on top of CUR, as `cd` would: an absolute word
# replaces it (and its unresolved state), a relative one is joined, an empty one changes nothing.
# Sets `_CCM_STEP` / `_CCM_STEPBAD`.
_ccm_step() {
    if [[ "$_CCM_DIRW" == /* ]]; then _CCM_STEP="$_CCM_DIRW" _CCM_STEPBAD=$_CCM_DIRBAD
    elif [[ -z "$_CCM_DIRW" ]]; then _CCM_STEP="$1" _CCM_STEPBAD=$2
    elif [[ -n "$1" ]]; then _CCM_STEP="${1%/}/$_CCM_DIRW" _CCM_STEPBAD=$(($2 | _CCM_DIRBAD))
    else _CCM_STEP="$_CCM_DIRW" _CCM_STEPBAD=$(($2 | _CCM_DIRBAD)); fi
}

# _ccm_note_gitdir VALUE
# A `GIT_DIR=` / `--git-dir` value. Git resolves an absolute one (or one the shell expands) before any
# `-C`, so while it holds the directory the commit lands in is the one it names, not the `-C` one.
# A relative value is no better: git opens `rel/.git` from its own cwd, so any `-C` scan would read
# another repository. An EMPTY value leaves the directory known: measured, git then fails outright
# ("not a git repository: ''"), so the commit never lands anywhere. The last assignment wins.
_ccm_note_gitdir() {
    if [[ -n "$1" ]]; then _CCM_GITDIR_SET=1
    else _CCM_GITDIR_SET=0; fi
}

# _note_wrapper_value WRAPPER OPTION VALUE INDEX OPTION_INDEX
# What a wrapper option's value means for the commit that follows: a directory it moves into
# (`env -C`, `sudo -D`) or a command line it re-splits (`env -S`). `sudo -R` is a chroot: it only marks
# the commit's directory as not nameable from the host (see _words_invoke_commit_once).
# A relative directory resolves against the one an earlier wrapper set; an absolute one replaces it.
# `-S` also records the index of its option word, so the re-split can replace both option and value.
_note_wrapper_value() {
    (($4 >= 0)) || return 0   # INDEX -1: _unwrap_scan only asks whether the option takes the next word
    case "$1:$2" in
        env:-C | env:--chdir | sudo:-D | sudo:--chdir)
            _ccm_dir_word "$3" "$4"
            # one invocation keeps its LAST value (GNU env, measured), so step from where THIS wrapper
            # started, never from its own earlier -C; only a later wrapper composes
            _ccm_step "$_CCM_WBASE" "$_CCM_WBASE_BAD"
            _CCM_WDIR="$_CCM_STEP" _CCM_WDIR_BAD=$_CCM_STEPBAD ;;
        sudo:-R | sudo:--chroot) _CCM_CHROOT=1 ;;
        env:-S | env:--split-string) _CCM_SPLIT_IDX=$4 _CCM_SPLIT_VAL="$3" _CCM_SPLIT_OPT=$5 ;;
    esac
}

# _scan_wrapper_option WRAPPER VALS WORD INDEX
# Read one option word of a wrapper. Sets `_CCM_PENDING` / `_CCM_POPT` when its value is the NEXT word.
# A short bundle is scanned left to right (`sudo -Eu root`): the first value-taking letter ends it, and
# takes the rest of the word as its value, or the next word when nothing follows.
_scan_wrapper_option() {
    local wrap=$1 vals=$2 w=$3 idx=$4 rest ch name
    _CCM_PENDING=0
    if [[ "$w" == --* ]]; then
        name="${w%%=*}"
        if [[ "$w" == *=* ]]; then _note_wrapper_value "$wrap" "$name" "${w#*=}" "$idx" "$idx"
        elif [[ "$vals" == *" $name "* ]]; then _CCM_PENDING=1 _CCM_POPT="$name"; fi
        return 0
    fi
    rest="${w#-}"
    while [[ -n "$rest" ]]; do
        ch="${rest:0:1}"
        rest="${rest:1}"
        [[ "$vals" == *" -$ch "* ]] || continue
        if [[ -n "$rest" ]]; then _note_wrapper_value "$wrap" "-$ch" "$rest" "$idx" "$idx"
        else _CCM_PENDING=1 _CCM_POPT="-$ch"; fi
        return 0
    done
}

# _ccm_wrapper_spec NAME
# Sets `_CCM_WVALS` (the options of wrapper NAME that take a value) and `_CCM_WNPOS` (how many operands
# come before its command). Returns 1 when NAME is no wrapper. Shared by _skip_prefix and _unwrap_scan.
_ccm_wrapper_spec() {
    _CCM_WNPOS=0
    case "$1" in
        env) _CCM_WVALS=' -u -C -S -a --unset --chdir --split-string --argv0 ' ;;
        sudo) _CCM_WVALS=' -u -g -h -p -a -c -C -D -R -r -T -t -U --user --group --host --prompt --chdir --chroot --role --type --other-user --close-from --command-timeout --login-class ' ;;
        doas) _CCM_WVALS=' -a -u -C ' ;;
        su | runuser) _CCM_WVALS=' -c -g -G -s -w --command --session-command --group --supp-group --shell --whitelist-environment ' _CCM_WNPOS=1 ;;   # the user
        script) _CCM_WVALS=' -c -E -I -O -T -m -o -B --command --echo --log-in --log-out --log-io --log-timing --logging-format --timing --output-limit ' _CCM_WNPOS=1 ;;   # the file
        nice) _CCM_WVALS=' -n --adjustment ' ;;
        ionice) _CCM_WVALS=' -c -n -p -P -u --class --classdata --pid --pgid --uid ' ;;
        time) _CCM_WVALS=' -f -o --format --output ' ;;
        exec) _CCM_WVALS=' -a ' ;;
        timeout) _CCM_WVALS=' -s -k --signal --kill-after ' _CCM_WNPOS=1 ;;
        xargs) _CCM_WVALS=' -a -d -E -I -L -n -P -s --arg-file --delimiter --max-args --max-procs --max-chars --process-slot-var ' ;;
        stdbuf) _CCM_WVALS=' -i -o -e --input --output --error ' ;;
        taskset | chrt) _CCM_WVALS='' _CCM_WNPOS=1 ;;   # the CPU mask / the priority
        flock) _CCM_WVALS=' -w -E -c --timeout --conflict-exit-code --command ' _CCM_WNPOS=1 ;;   # the lock file
        strace) _CCM_WVALS=' -o -e -p -P -s -u -E -a -b -S -U -X -O -I --output --trace --attach --string-limit --user --env --signal --abbrev --status --inject --fault ' ;;
        chroot) _CCM_WVALS=' --userspec --groups ' _CCM_WNPOS=1 ;;   # the new root
        setsid | command | builtin | nohup | coproc) _CCM_WVALS='' ;;
        *) return 1 ;;
    esac
}

# _skip_prefix I
# Sets `_CCM_NEXT` to the index in `_CMD_WORDS`, from I on, of the command word that follows every
# leading redirection (#1158), `NAME=value` assignment, reserved word (`!`, `if`, `{`, #1173) and
# wrapper word with its own options (`env -u X`, `command`, `builtin`, `exec`, `time -p`, `nohup`,
# `sudo -u x`, `nice -n N`, `ionice -c N`, `timeout 10`, `xargs -n 1`, `flock FILE`, ...), in any order
# (#1166). `git` and `rtk` are never skipped, so this only adds hits. A bare fd word (`2`, `1-`, `-`) is
# skipped too, the tail of a `2>&1` that was cut at its `&`. Over-reading only.
# With `_CCM_LAZY=1` a wrapper's option never takes the next word as its value: `sudo -h git commit`
# (`-h` is also "help") reads both ways, see _words_invoke_commit.
# Also sets `_CCM_WDIR` / `_CCM_WDIR_BAD` (the directory `env -C` / `sudo -D` moves into, and whether
# it holds an expansion), `_CCM_CHROOT` (`sudo -R`), `_CCM_GITDIR_SET` (an absolute or expanded
# `GIT_DIR=` is set: it is no directory to `git -C` into, and it beats every `-C`, #1175) and
# `_CCM_SPLIT_IDX` / `_CCM_SPLIT_VAL` (an `env -S` value, else -1). `GIT_WORK_TREE=` publishes nothing.
_skip_prefix() {
    local i=$1 w vals wrap='' wseen=0 pending=0 popt='' popt_i=-1 npos=0 rest
    _CCM_QUERY=0 _CCM_WDIR='' _CCM_WDIR_BAD=0 _CCM_SPLIT_IDX=-1 _CCM_SPLIT_VAL='' _CCM_SPLIT_OPT=-1
    _CCM_PFX_EXP=0 _CCM_GITDIR_SET=0 _CCM_CHROOT=0 _CCM_WBASE='' _CCM_WBASE_BAD=0 _CCM_WTREE=0 _CCM_INDEX=0
    # Bounded by the array, not by an empty word: an option's value may be '' (`env -S ''`)
    while ((i < ${#_CMD_WORDS[@]})); do
        w="${_CMD_WORDS[i]}"
        # A redirection never ends a wrapper's option list: `env > f -u X git commit` (#1172)
        if _redir_len "$i"; then i=$((i + _CCM_RLEN)); continue; fi
        if ((pending)); then
            # the option's own index, not i - 1: a redirect may sit between (`env -S > f 'git ...'`)
            pending=0
            (("${_CMD_QLEAD[i]:-0}" & 8)) && _CCM_PFX_EXP=1
            _note_wrapper_value "$wrap" "$popt" "$w" "$i" "$popt_i"
            i=$((i + 1))
            continue
        fi
        [[ -n "$w" ]] || break   # an empty command name runs nothing
        # Once a wrapper has started, every word up to the command is one of ITS arguments (options,
        # `NAME=value` operands, operands), and an unquoted expansion in it word-splits: `env FOO=$X git`
        # (measured) may inject `GIT_DIR=..`. A shell prefix `FOO=$X env ..` does not split, hence
        # `wseen`. Such a word that is no option or assignment is also read as one and skipped, unless
        # it fills a positional slot (`timeout $T git`, `flock $L git`): that falls through to `npos`.
        if ((wseen)) && (("${_CMD_QLEAD[i]:-0}" & 8)); then
            _CCM_PFX_EXP=1
            if ((npos == 0)) && [[ -n "$wrap" && "$w" != -* && ! "$w" =~ $_CCM_ASSIGN_RE ]]; then
                i=$((i + 1))
                continue
            fi
        fi
        if [[ -n "$wrap" && "$w" == -* ]]; then
            # `command -v` / `-V` only looks the name up, wherever it sits in the option list
            [[ "$wrap" == command && "$w" != -- && "$w" == *[vV]* ]] && _CCM_QUERY=1
            _scan_wrapper_option "$wrap" "$vals" "$w" "$i"
            if ((_CCM_PENDING && !_CCM_LAZY)); then pending=1 popt="$_CCM_POPT" popt_i=$i; fi
            i=$((i + 1))
            continue
        fi
        if ((npos > 0)); then npos=$((npos - 1)); i=$((i + 1)); continue; fi   # timeout's duration
        wrap=''
        if [[ "$w" =~ $_CCM_ASSIGN_RE || "$w" =~ ^([0-9]+-?|-)$ ]]; then
            [[ "$w" == GIT_DIR=* ]] && _ccm_note_gitdir "${w#GIT_DIR=}"
            [[ "$w" == GIT_DIR+=* ]] && _ccm_note_gitdir "${w#GIT_DIR+=}"
            [[ "$w" == GIT_WORK_TREE=* || "$w" == GIT_WORK_TREE+=* ]] && _CCM_WTREE=1   # the commit reads its files from that tree (#1179)
            [[ "$w" == GIT_INDEX_FILE=* || "$w" == GIT_INDEX_FILE+=* ]] && _CCM_INDEX=1   # and commits whatever that index holds
            i=$((i + 1))
            continue
        fi
        if [[ "$_CCM_RESERVED" == *" $w "* ]]; then i=$((i + 1)); continue; fi
        if [[ "$w" == '('* ]]; then   # `(git commit)`: the subshell opener glued to the command
            rest="${w#"${w%%[!(]*}"}"
            if [[ -z "$rest" ]]; then i=$((i + 1)); else _CMD_WORDS[i]="$rest"; fi
            continue
        fi
        _ccm_wrapper_spec "${w##*/}" || break
        vals="$_CCM_WVALS" npos=$_CCM_WNPOS
        wrap="${w##*/}" wseen=1
        [[ "$wrap" == chroot ]] && _CCM_CHROOT=1   # its paths are the jail's, not the host's (#1179)
        _CCM_WBASE="$_CCM_WDIR" _CCM_WBASE_BAD=$_CCM_WDIR_BAD
        i=$((i + 1))
    done
    _CCM_NEXT=$i
}

# _words_invoke_commit
# Return 0 if the global `_CMD_WORDS` (ONE simple command's words) is a `git commit` invocation: any
# leading redirections, assignments and wrapper words (_skip_prefix), an optional `rtk` / `rtk
# proxy` prefix, the git binary (bare or an absolute path), any run of global flags, then the
# literal subcommand `commit`, with redirections allowed between all of these (#1166). On a match,
# sets COMMIT_COMMAND_GIT_DIR and `_COMMIT_ARGS_FROM` (the index of the first word after `commit`).
# Read up to three ways, a hit on any one counts (#1173): as written, with no wrapper option taking a
# value (`sudo -h git commit`: `-h` may be "help"), and with an `env -S` value re-split into words.
_words_invoke_commit() {
    local lazy split_idx=-1 split_val='' split_opt=-1 split_pfx=0 raw_dir raw_unres raw_from raw_split
    for lazy in 0 1; do
        _CCM_LAZY=$lazy
        if _words_invoke_commit_once; then
            _CCM_LAZY=0
            # `env -S '-C /d' git commit`: env reads the value as ITS options, so when both readings
            # hit, the expanded one knows the directory (#1175). The raw hit stays the fallback.
            if ((!lazy && _CCM_SPLIT_IDX >= 0 && _CCM_SPLIT_OPT >= 0)); then
                raw_dir="$COMMIT_COMMAND_GIT_DIR" raw_unres="$COMMIT_COMMAND_GIT_DIR_UNRESOLVED" raw_from=$_COMMIT_ARGS_FROM raw_split="$_CCM_SPLIT_VAL"   # the retry resets _CCM_SPLIT_VAL
                _ccm_try_split "$_CCM_SPLIT_IDX" "$_CCM_SPLIT_VAL" "$_CCM_SPLIT_OPT" "$_CCM_PFX_EXP" && return 0
                COMMIT_COMMAND_GIT_DIR="$raw_dir" COMMIT_COMMAND_GIT_DIR_UNRESOLVED="$raw_unres" _COMMIT_ARGS_FROM=$raw_from
                # The re-split missed, but env still reads the value its own way: do not publish the raw dir
                if ((!raw_unres)) && _ccm_split_unmodelled "$raw_split"; then
                    COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON=split
                fi
            fi
            return 0
        fi
        if ((!lazy)); then split_idx=$_CCM_SPLIT_IDX split_val="$_CCM_SPLIT_VAL" split_opt=$_CCM_SPLIT_OPT split_pfx=$_CCM_PFX_EXP; fi
    done
    _CCM_LAZY=0
    ((split_idx >= 0 && split_opt >= 0)) || return 1
    _ccm_try_split "$split_idx" "$split_val" "$split_opt" "$split_pfx"
}

# _ccm_split_unmodelled VALUE
# True when an `env -S` VALUE holds something env reads differently from the tokenizer: a backslash or
# `${` (GNU gives `\_`, `\c`, `\$` and `${VAR}` meanings) or a `<` / `>` (env keeps them literal, the
# tokenizer would drop `>out` as a redirection). Applies on a re-split hit AND on its fallback.
_ccm_split_unmodelled() {
    [[ "$1" == *['\<>']* || "$1" == *'${'* ]]
}

# _ccm_try_split IDX VALUE OPT_IDX OUTER_PFX_EXP
# The retry resets the prefix state, so OUTER_PFX_EXP (an unquoted expansion the raw reading saw in
# its prefix) is carried over: the result stays unresolved, as it does for an unmodelled VALUE.
# Re-read `_CMD_WORDS` with the `env -S` option word (OPT_IDX) and its value (IDX) replaced by VALUE
# split into words. Return 0 when that reading is a `git commit` (the words stay replaced, so the
# callers read the message arguments from them); on a miss the words are restored and 1 is returned.
# env splits but does not expand: `~` and globs in VALUE are text, so the tilde bit is dropped.
_ccm_try_split() {
    local split_idx=$1 split_val="$2" split_opt=$3 outer_pfx=${4:-0} k
    local -a saved_w saved_q head_w head_q tail_w tail_q new_w new_q seg_w seg_q seg_s
    saved_w=(${_CMD_WORDS[@]+"${_CMD_WORDS[@]}"})
    saved_q=(${_CMD_QLEAD[@]+"${_CMD_QLEAD[@]}"})
    head_w=("${_CMD_WORDS[@]:0:split_opt}")
    head_q=("${_CMD_QLEAD[@]:0:split_opt}")
    tail_w=("${_CMD_WORDS[@]:split_idx+1}")
    tail_q=("${_CMD_QLEAD[@]:split_idx+1}")
    # The nested tokenize must leave the caller's arrays alone: _for_each_command is still reading
    # _SEGMENT_QLEAD / _SEGMENT_SOFT for the words after this command (#1174).
    seg_w=(${_SEGMENT_WORDS[@]+"${_SEGMENT_WORDS[@]}"})
    seg_q=(${_SEGMENT_QLEAD[@]+"${_SEGMENT_QLEAD[@]}"})
    seg_s=(${_SEGMENT_SOFT[@]+"${_SEGMENT_SOFT[@]}"})
    # env -S splits on blanks and quotes only: `>` is text, not a redirection (#1177)
    _tokenize_segment "$split_val" '' '' 1
    for k in "${!_SEGMENT_QLEAD[@]}"; do _SEGMENT_QLEAD[k]=$((_SEGMENT_QLEAD[k] & ~14)); done
    new_w=(${head_w[@]+"${head_w[@]}"} ${_SEGMENT_WORDS[@]+"${_SEGMENT_WORDS[@]}"} ${tail_w[@]+"${tail_w[@]}"})
    new_q=(${head_q[@]+"${head_q[@]}"} ${_SEGMENT_QLEAD[@]+"${_SEGMENT_QLEAD[@]}"} ${tail_q[@]+"${tail_q[@]}"})
    k=${#_SEGMENT_WORDS[@]}
    _SEGMENT_WORDS=(${seg_w[@]+"${seg_w[@]}"})
    _SEGMENT_QLEAD=(${seg_q[@]+"${seg_q[@]}"})
    _SEGMENT_SOFT=(${seg_s[@]+"${seg_s[@]}"})
    _CMD_WORDS=(${new_w[@]+"${new_w[@]}"})
    _CMD_QLEAD=(${new_q[@]+"${new_q[@]}"})
    if ((k)) && _words_invoke_commit; then
        if ((!COMMIT_COMMAND_GIT_DIR_UNRESOLVED)) \
            && { ((outer_pfx)) || _ccm_split_unmodelled "$split_val"; }; then
            COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1
            if ((outer_pfx)); then COMMIT_COMMAND_GIT_DIR_REASON='prefix'; else COMMIT_COMMAND_GIT_DIR_REASON='split'; fi
        fi
        return 0
    fi
    _CMD_WORDS=(${saved_w[@]+"${saved_w[@]}"})
    _CMD_QLEAD=(${saved_q[@]+"${saved_q[@]}"})
    return 1
}

_words_invoke_commit_once() {
    local -a words
    local i=0 dir='' dir_bad=0 flag unres=0 reason=''

    _skip_prefix 0
    ((_CCM_QUERY)) && return 1   # `command -v git commit` only looks git up
    i=$_CCM_NEXT
    words=("${_CMD_WORDS[@]:-}")   # after _skip_prefix: it may have peeled a `(` off a word

    # `rtk` / `rtk proxy` prefix (RTK.md's proxy and its raw escape hatch).
    if [[ "${words[i]:-}" && "${words[i]##*/}" == "rtk" ]]; then
        i=$((i + 1))
        while _redir_len "$i"; do i=$((i + _CCM_RLEN)); done
        if [[ "${words[i]:-}" == "proxy" ]]; then
            i=$((i + 1))
            while _redir_len "$i"; do i=$((i + _CCM_RLEN)); done
        fi
    fi

    # The binary itself: `git` or any path ending in `/git`.
    [[ "${words[i]:-}" && "${words[i]##*/}" == "git" ]] || return 1
    i=$((i + 1))

    # Global flags sit between the binary and the subcommand. `-C` is captured rather than merely
    # skipped, because it changes WHICH repository the commit lands in.
    while :; do
        while _redir_len "$i"; do i=$((i + _CCM_RLEN)); done
        # an unquoted expansion may word-split into options (`git $X commit`): read it as one
        if (("${_CMD_QLEAD[i]:-0}" & 8)); then _CCM_PFX_EXP=1
        elif [[ "${words[i]:-}" != -* ]]; then break; fi
        flag="${words[i]}"
        [[ "$flag" == --git-dir=* ]] && _ccm_note_gitdir "${flag#--git-dir=}"
        [[ "$flag" == --work-tree || "$flag" == --work-tree=* ]] && _CCM_WTREE=1
        i=$((i + 1))
        if [[ "$_GIT_VALUE_FLAGS" == *" $flag "* ]]; then
            # a redirection may sit between the option and its value: `git -C > f /tmp commit`
            while _redir_len "$i"; do i=$((i + _CCM_RLEN)); done
            # repeated -C compose like successive cds: `-C /a -C b` is /a/b
            (("${_CMD_QLEAD[i]:-0}" & 8)) && _CCM_PFX_EXP=1
            if [[ "$flag" == "-C" ]]; then
                _ccm_dir_word "${words[i]:-}" "$i"
                _ccm_step "$dir" "$dir_bad"
                dir="$_CCM_STEP" dir_bad=$_CCM_STEPBAD
            fi
            [[ "$flag" == "--git-dir" ]] && _ccm_note_gitdir "${words[i]:-}"
            [[ "$flag" == "-c" && "${words[i],,}" == core.worktree* ]] && _CCM_WTREE=1
            i=$((i + 1))
        fi
    done

    # `(git commit)` leaves the `)` glued to the subcommand word
    [[ "${words[i]:-}" == commit || "${words[i]:-}" =~ ^commit\)+$ ]] || return 1

    # The directory the commit lands in: `git -C` (under an `env -C` / `sudo -D` move when relative),
    # else that move itself. Git's own order: an absolute GIT_DIR / --git-dir beats every `-C`.
    _CCM_DIRW="$dir" _CCM_DIRBAD=$dir_bad
    _ccm_step "$_CCM_WDIR" "$_CCM_WDIR_BAD"
    dir="$_CCM_STEP" dir_bad=$_CCM_STEPBAD
    # A sudo chroot: a path inside the jail is not a host path. `..` and absolute symlinks in it make
    # any join of <root> and <dir> a guess, and its cwd is invisible from here: not nameable.
    # The words are unexpanded: `-C "$PWD"` would reach the secret guard as `git -C '$PWD'`, fail,
    # and skip the scan. A word the shell would expand publishes no dir, and says so through
    # COMMIT_COMMAND_GIT_DIR_UNRESOLVED, so a guard can fail closed instead of scanning the cwd.
    # An unquoted expansion anywhere in the option prefix (`git -C $X -C /abs`, X="/t --git-dir=/o") may
    # inject options, so no later literal `-C` can be trusted either.
    if ((dir_bad)); then dir='' unres=1 reason=expansion; fi
    if ((_CCM_PFX_EXP)); then dir='' unres=1 reason=prefix; fi
    ((_CCM_GITDIR_SET)) && dir='' unres=1 reason=gitdir
    ((_CCM_CHROOT)) && dir='' unres=1 reason=chroot
    ((_CCM_INDEX)) && dir='' unres=1 reason=index
    ((_CCM_WTREE)) && dir='' unres=1 reason=worktree
    COMMIT_COMMAND_GIT_DIR="$dir"
    # shellcheck disable=SC2034  # read by the hooks that source this file
    COMMIT_COMMAND_GIT_DIR_UNRESOLVED=$unres
    # shellcheck disable=SC2034  # read by the hooks that source this file
    COMMIT_COMMAND_GIT_DIR_REASON=$reason
    _COMMIT_ARGS_FROM=$((i + 1))
    return 0
}

# _segment_invokes_commit SEGMENT
# Return 0 if SEGMENT is a `git commit` invocation anchored at its own start (see
# _words_invoke_commit). On a match, sets COMMIT_COMMAND_GIT_DIR.
_segment_invokes_commit() {
    _tokenize_segment "$1"
    _CMD_WORDS=("${_SEGMENT_WORDS[@]:-}")
    _CMD_QLEAD=("${_SEGMENT_QLEAD[@]:-}")
    _words_invoke_commit
}

# _join_continuations
# stdin -> stdout with each `\<NL>` line continuation removed (#1152): bash joins the lines, so
# `git \<NL> commit` is one command. Only an ODD run of backslashes before the newline continues
# the line; an even run is escaped backslashes and the newline stays a separator.
# ponytail: deliberately quote- and comment-blind. A real lexer here (tried: a comment/quote
# tracker) desynced on $'..', $(..) and multi-line quotes, each hiding a commit. The caller instead
# takes the UNION of this reading and the unjoined one, so the join can never hide what the
# unjoined text shows.
_join_continuations() {
    sed -zE ':a; s/(^|[^\\])((\\\\)*)\\\n/\1\2/; ta'
}

# _ccm_close_subst TEXT
# TEXT is what follows a `$(`. Sets `_CCM_SUB_INNER` to the text up to the matching `)` and
# `_CCM_SUB_LEN` to its length with that `)`; a `(` / `)` inside quotes does not count (`$(git commit -m
# "fix(x): y")`). Returns 1 when the `)` never comes.
_ccm_close_subst() {
    local t="$1" n=${#1} j=0 d=1 q='' c
    while ((j < n)); do
        c="${t:j:1}"
        if [[ -n "$q" ]]; then
            if [[ "$c" == "\\" && "$q" == '"' ]]; then j=$((j + 2)); continue; fi
            [[ "$c" == "$q" ]] && q=''
        else
            case "$c" in
                \\) j=$((j + 2)); continue ;;
                "'" | '"') q="$c" ;;
                '(') d=$((d + 1)) ;;
                ')') d=$((d - 1)); if ((d == 0)); then _CCM_SUB_INNER="${t:0:j}" _CCM_SUB_LEN=$((j + 1)); return 0; fi ;;
            esac
        fi
        j=$((j + 1))
    done
    return 1
}

# _ccm_cut_string TEXT QUOTE
# TEXT starts just after an opening QUOTE. Sets `_CCM_CUT` to the string's content and `_CCM_CUT_LEN` to
# its length in TEXT with the closing quote. A `"` string honours `\"` and `\\` (undone in the content);
# a `'` string ends at the next `'`. Returns 1 when the closing quote never comes.
_ccm_cut_string() {
    local t="$1" qc="$2" j=0 n=${#1} c out=''
    if [[ "$qc" == "'" ]]; then
        [[ "$t" == *"'"* ]] || return 1
        _CCM_CUT="${t%%"'"*}" _CCM_CUT_LEN=$((${#_CCM_CUT} + 1))
        return 0
    fi
    while ((j < n)); do
        c="${t:j:1}"
        if [[ "$c" == "\\" && "${t:j+1:1}" == [\\\"\$\`] ]]; then out+="${t:j+1:1}"; j=$((j + 2)); continue; fi
        if [[ "$c" == '"' ]]; then _CCM_CUT="$out" _CCM_CUT_LEN=$((j + 1)); return 0; fi
        out+="$c"; j=$((j + 1))
    done
    return 1
}

# _ccm_cut_word TEXT
# TEXT starts at a shell word. Sets `_CCM_CUT` to the word's value with its quoting removed and
# `_CCM_CUT_LEN` to its length in TEXT. Returns 1 on an empty word or a quote that never closes.
_ccm_cut_word() {
    local t="$1" j=0 n=${#1} c out=''
    while ((j < n)); do
        c="${t:j:1}"
        case "$c" in
            "'" | '"') _ccm_cut_string "${t:j+1}" "$c" || return 1; out+="$_CCM_CUT"; j=$((j + 1 + _CCM_CUT_LEN)) ;;
            \\) out+="${t:j+1:1}"; j=$((j + 2)) ;;
            [[:space:]\;\&\|\(\)\<\>]) break ;;
            *) out+="$c"; j=$((j + 1)) ;;
        esac
    done
    ((j > 0)) || return 1
    _CCM_CUT="$out" _CCM_CUT_LEN=$j
}

# Words that may stand in front of a command: a wrapper, or a reserved word (see _unwrap_scan).
_CCM_PFX_WORDS=' env sudo doas nice ionice time exec timeout xargs stdbuf taskset chrt flock strace setsid command builtin nohup coproc su runuser script export local declare readonly typeset ! { if then do else elif while until '

# _ccm_has_commit_in TEXT: true when a simple command of TEXT is a git commit. Leaves the
# COMMIT_COMMAND_* answer of the caller alone.
_ccm_has_commit_in() {
    local sd="$COMMIT_COMMAND_GIT_DIR" su="$COMMIT_COMMAND_GIT_DIR_UNRESOLVED" sr="${COMMIT_COMMAND_GIT_DIR_REASON:-}"
    _CCM_HIT=0
    _for_each_command "$1" _note_commit_hit
    COMMIT_COMMAND_GIT_DIR="$sd" COMMIT_COMMAND_GIT_DIR_UNRESOLVED="$su" COMMIT_COMMAND_GIT_DIR_REASON="$sr"
    ((_CCM_HIT))
}

# _unwrap_exec COMMAND
# Sets `_CCM_UNWRAPPED` to COMMAND with two shapes that run a command inside a word opened up into
# `NAME= ; cmd ;` (#1177): the substitution of an assignment (`FOO=$(cmd)`, `FOO="$(cmd)"`, backticks),
# and the quoted shell string of `su` / `flock` / `script` `-c STRING` (`--command STRING`), so each
# command in it is read on its own. A reading to ADD to the as-written one, never to replace it.
# Sets `_CCM_UNWRAP_C=1` when a `-c` string holds a git commit: it runs under the OUTER command's
# directory, which the opened-up text no longer carries (see command_has_git_commit).
# Quote-aware: text inside '..' or ".." is never opened up (`echo 'FOO=$(x)'` stays a mention).
# ponytail: a backtick substitution ends at the next backtick (no nesting), and a `-c` string ends at
# the next quote of its own kind. Upgrade to the tokenizer's `$(` tracking if a nested form hides a commit.
_unwrap_exec() {
    _CCM_UNWRAP_C=0
    # the scan is a bash loop over every character: skip it when nothing in the text can be opened up,
    # or when no `commit` word exists to find in it.
    # ponytail: a commit word split by quotes (`co""mmit`) inside a `-c` string is then not opened.
    if [[ "$1" != *commit* ]] || [[ "$1" != *'$('* && "$1" != *'`'* && ! "$1" =~ (^|[[:space:]])-[A-Za-z]*c|-command ]]; then
        _CCM_UNWRAPPED="$1"
        return 0
    fi
    _unwrap_scan "$1"
}

_unwrap_scan() {
    local s="$1" n=${#1} i=0 c q='' out='' ws=1 wrap=0 head=1 skip=0 pvopt=0 len rest m name after inner dq start tail norm base
    local cw='' cwvals='' npos=0   # the wrapper whose arguments are being read, its value options, its operands left
    while ((i < n)); do
        c="${s:i:1}"
        if [[ -n "$q" ]]; then
            if [[ "$c" == "\\" && "$q" == '"' ]]; then out+="${s:i:2}"; i=$((i + 2)); continue; fi
            [[ "$c" == "$q" ]] && q=''
            out+="$c"; i=$((i + 1)); continue
        fi
        # a line continuation is no word: `sudo \<NL> su -c '..'` is one command to the shell
        if [[ "$c" == "\\" && "${s:i+1:1}" == $'\n' ]]; then i=$((i + 2)); continue; fi
        # the apostrophe of `# don't` opens no quote: a comment runs to the end of its line
        if ((ws)) && [[ "$c" == '#' ]]; then
            while ((i < n)) && [[ "${s:i:1}" != $'\n' ]]; do i=$((i + 1)); done
            continue
        fi
        # `$'it\'s'`: an ANSI-C string ends at the first `'` no backslash escapes
        if [[ "$c" == '$' && "${s:i+1:1}" == "'" ]]; then
            len=2
            while ((i + len < n)) && [[ "${s:i+len:1}" != "'" ]]; do
                [[ "${s:i+len:1}" == "\\" ]] && len=$((len + 1))
                len=$((len + 1))
            done
            len=$((len + 1)); out+="${s:i:len}"; i=$((i + len)); ws=0; continue
        fi
        if ((ws)) && [[ "$c" != [[:space:]\;\&\|\(\)] ]]; then
            rest="${s:i:256}"   # the regexes below need the word head only: a long tail made this quadratic
            if [[ "$rest" =~ ^([0-9]+|\&)?(\>\>|\>\||\>\&|\<\<\<|\<\<|\<\&|\<\>|\>|\<) ]]; then
                # a redirection is no command word; a bare one takes the NEXT word as its target
                m="${BASH_REMATCH[0]}"
                [[ "${rest:${#m}:1}" =~ ^[^[:space:]\;\&\|\(\)]$ ]] || skip=1
            elif ((head)) && [[ "$rest" =~ ^[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?\+?= ]]; then   # not in argument position
                name="${BASH_REMATCH[0]}" after="${s:i+${#BASH_REMATCH[0]}}" dq=0 inner='' len=0
                if [[ "$after" == '"'* ]]; then dq=1 after="${after:1}"; fi
                # `FOO=a$(cmd)`: literal text before the substitution is part of the name side (#1186)
                if ((!dq)) && [[ "$after" =~ ^([^[:space:]\$\`\'\"\;\&\|\(\)]+)(\$\(.*)$ ]]; then
                    name+="${BASH_REMATCH[1]}" after="${BASH_REMATCH[2]}"
                fi
                if [[ "$after" == '$('* ]]; then
                    if _ccm_close_subst "${after:2}"; then inner="$_CCM_SUB_INNER" len=$((2 + _CCM_SUB_LEN)); fi
                elif [[ "$after" =~ ^\`([^\`]*)\` ]]; then
                    inner="${BASH_REMATCH[1]}" len=${#BASH_REMATCH[0]}
                fi
                if ((len)); then
                    _unwrap_scan "$inner"; inner="$_CCM_UNWRAPPED"   # `FOO=$(su -c '..')`: nested
                    out+="$name ; $inner ;"
                    i=$((i + ${#name} + dq + len))
                    if ((dq)); then
                        # `FOO="$(cmd)/sub"`: the quote goes on past the substitution, so keep it balanced
                        if [[ "${s:i:1}" == '"' ]]; then i=$((i + 1)); else out+=' "' q='"'; fi
                    fi
                    ws=0; continue
                fi
            elif [[ "$rest" =~ ^(\\.|\'[^\']*\'|\"[^\"]*\"|[^[:space:]\;\&\|\(\)\'\"\\])+ ]]; then
                norm="${BASH_REMATCH[0]//[\\\'\"]/}" base="${norm##*/}"
                if ((skip)); then skip=0
                elif [[ "$norm" == -* ]]; then
                    # only an option of the wrapper's own table takes the next word (`env -i echo` does not)
                    pvopt=1
                    if [[ -n "$cw" ]]; then _scan_wrapper_option "$cw" "$cwvals" "$norm" -1; pvopt=$_CCM_PENDING; fi
                else
                    # a wrapper opens a string only in command position: `echo su -c '..'` mentions it. The
                    # first word decides: a wrapper or reserved word lets every later word through (`env -C
                    # /r flock /l -c '..'`), anything else (`echo`) closes the command to wrappers. A `git`
                    # word is the command itself, so a `-c` after it is git's (`flock /l git -c k=v commit`).
                    if ((pvopt)); then :   # the value of the option before
                    elif [[ "$_CCM_PFX_WORDS" == *" $base "* ]]; then
                        ((head == 1)) && head=2
                        if ((head == 2)); then
                            cw='' cwvals='' npos=0
                            _ccm_wrapper_spec "$base" && cw="$base" cwvals="$_CCM_WVALS" npos=$_CCM_WNPOS
                        fi
                    elif ((head == 1)); then head=0
                    elif ((head == 2 && npos > 0)); then npos=$((npos - 1))   # su's user, flock's lock file
                    elif { ((head == 2)) && [[ "$cw" == flock ]]; } \
                        || { ((head == 2 && !wrap)) && [[ "$norm" != */* && ! "$norm" =~ ^[0-9] && ! "$norm" =~ $_CCM_ASSIGN_RE ]]; }; then
                        # `sudo echo su -c ..`: a bare word that is no option value or operand is the command.
                        # After flock's lock file it always is (`flock /l grep -c '..'`): flock reads `-c` only
                        # right after the file. su and script permute their options, so they stay open.
                        head=0 wrap=0
                    fi
                    case "$base" in
                        git | rtk) wrap=0 ;;
                        su | runuser | flock | script) ((head == 2)) && wrap=1 ;;
                    esac
                    pvopt=0
                fi
                # The value is one shell WORD, however it is quoted: `'git '"commit"`, `git\ commit` and
                # `git' commit'` all run `git commit`. An attached bare value (`-cgit`) is not read.
                if ((wrap)) && [[ "$rest" =~ ^(-[A-Za-z]*c[[:space:]]*|--command=|--command[[:space:]]+|--session-command(=|[[:space:]]+)) ]] \
                    && [[ "${BASH_REMATCH[0]}" == *[[:space:]=] || "${rest:${#BASH_REMATCH[0]}:1}" == [\'\"] ]]; then
                    start=$((i + ${#BASH_REMATCH[0]}))
                    tail="${s:start}"
                    if _ccm_cut_word "$tail"; then
                        len=$_CCM_CUT_LEN inner="$_CCM_CUT"
                        _unwrap_scan "$inner"; inner="$_CCM_UNWRAPPED"
                        _ccm_has_commit_in "$inner" && _CCM_UNWRAP_C=1   # the opened-up text: assignments inside count
                        out+=" ; $inner ;"
                        i=$((start + len))
                        ws=0; continue
                    fi
                fi
            fi
        fi
        # `>&2`, `<&3`, `&>f`: the `&` belongs to a redirection, it is no boundary
        if [[ "$c" == '&' && ( "${out: -1}" == [\<\>] || "${s:i+1:1}" == '>' ) ]]; then
            out+="$c"; i=$((i + 1)); ws=0; continue
        fi
        case "$c" in
            \\) out+="${s:i:2}"; i=$((i + 2)); ws=0; continue ;;
            "'" | '"') q="$c"; out+="$c"; i=$((i + 1)); ws=0; continue ;;
            [\;\&\|$'\n'\(\)]) wrap=0 head=1 skip=0 ws=1 cw='' cwvals='' npos=0 pvopt=0; out+="$c"; i=$((i + 1)); continue ;;
            [[:space:]]) ws=1; out+="$c"; i=$((i + 1)); continue ;;
        esac
        out+="$c"; i=$((i + 1)); ws=0
    done
    _CCM_UNWRAPPED="$out"
}

# --- where the commit really runs: cd, subshells, exported git variables (#1179) --------------------
#
# The directory a commit lands in is the shell's working directory when it runs, moved by every `cd`
# before it, undone when a `( .. )` subshell ends, and overridden by exported `GIT_*` variables. The
# walk below reads the commands in order and keeps that state. Anything it cannot read for certain
# (`cd -`, an expanded path, a `cd` inside `if` / `case` / a function or next to `|`, `||`, `&`)
# leaves the directory unknown, and a commit after it is unresolved.

# Boundary flags kept in `_SEGMENT_QLEAD` for a boundary word (a word's own flags use bits 1, 2, 4 and 8,
# see _ccm_wflags, so these cannot collide): 16 a `)`, 32 a single `|` (pipe), 64 a lone `&`
# (background), 128 either `&` of `&&`, 256 either `|` of `||`; 0 for `;` and a newline. A reader only
# looks at them through _CMD_END (what ended this command) and _CMD_PREV (what ended the one before).

# The walk keeps a stack of open `( .. )` subshells and `{ .. }` groups. A frame holds the state to go
# back to: cwd, whether it is unknown, whether a cd made it tentative, and whether the group is a
# pipeline element (it then runs in a subshell).
# _ccw_push KIND SUBSHELL FUNCTION: open a frame (KIND p subshell, g group) on the current state. A
# FUNCTION frame is a function body: its commands run later, wherever the function is called.
_ccw_push() {
    _CCW_FK+=("$1") _CCW_FC+=("$_CCW_CWD") _CCW_FB+=("$_CCW_BAD") _CCW_FT+=("$_CCW_TENT") _CCW_FS+=("$2") _CCW_FF+=("${3:-0}")
    ((${3:-0})) && _CCW_FUNC=$((_CCW_FUNC + 1))
    return 0
}

# _ccw_pop KIND FORCE: close the top frame. A frame of the other kind is a stack the walk cannot keep
# straight (a `case` pattern `)`, a stray `}`): that is DESYNC, and a commit is then unresolved. A
# subshell restores the state it was opened on; a group only when FORCE or it was a pipeline element.
_ccw_pop() {
    local n=${#_CCW_FK[@]}
    if ((!n)); then
        ((_CCW_CDEPTH || _CCW_FUNC)) || _CCW_DESYNC=1   # `f()` and a case pattern leave a `)` with nothing open
        return 0
    fi
    n=$((n - 1))
    ((_CCW_FF[n])) && _CCW_FUNC=$((_CCW_FUNC - 1))
    if [[ "${_CCW_FK[n]}" != "$1" ]]; then
        _CCW_DESYNC=1
    elif [[ "$1" == p ]] || (($2 || _CCW_FS[n])); then
        _CCW_CWD="${_CCW_FC[n]}" _CCW_BAD="${_CCW_FB[n]}" _CCW_TENT="${_CCW_FT[n]}"
    fi
    _CCW_FK=("${_CCW_FK[@]:0:n}") _CCW_FC=("${_CCW_FC[@]:0:n}") _CCW_FB=("${_CCW_FB[@]:0:n}")
    _CCW_FT=("${_CCW_FT[@]:0:n}") _CCW_FS=("${_CCW_FS[@]:0:n}") _CCW_FF=("${_CCW_FF[@]:0:n}")
}


# _ccw_fold PATH: PATH with its `.` and `..` segments folded lexically into `_CCW_FOLDED`. That is where
# bash's default `cd -L` stands: `cd /safe/link/..` is /safe, whatever the link points to.
_ccw_fold() {
    local -a out=()
    local rest="$1/" p n
    while [[ -n "$rest" ]]; do
        p="${rest%%/*}"
        rest="${rest#*/}"
        case "$p" in
            '' | .) ;;
            ..) n=${#out[@]}; ((n)) && out=("${out[@]:0:n - 1}") ;;
            *) out+=("$p") ;;
        esac
    done
    local IFS=/
    printf -v _CCW_FOLDED '/%s' "${out[*]:-}"   # not $(..): it would strip a trailing newline
}

# _ccw_cd: the current `_CMD_WORDS` is a `cd`. Its effect is certain only when it runs in the shell the
# commit runs in, is not conditional, and bash can say where it lands. A cd that does not lead into the
# commit through `&&` is TENTATIVE (it may have failed, and the next list runs anyway): _ccw_note taints
# the walk when the next list starts.
_ccw_cd() {
    local k op step i
    local -a opidx=()
    _CCW_SEEN=1
    # a pipe on either side, a background job on its left, a conditional position, a compound command
    # a `!` in front inverts it: `! cd /r && git commit` commits only when the cd FAILED
    if ((_CCW_REDEF || _CCW_NEG || _CCW_CDEPTH || _CCW_FUNC || (_CMD_PREV & 288) || (_CMD_END & 96))); then _CCW_BAD=1; return 0; fi
    if (((_CMD_PREV & 128) && !_CCW_LISTPURE)); then _CCW_BAD=1; return 0; fi
    # the operands: every word after `cd` that is no redirection (`>/dev/null`, `2>&1`, `&>f`)
    i=1
    while ((i < ${#_CMD_WORDS[@]})); do
        if _redir_len "$i"; then i=$((i + _CCM_RLEN)); else opidx+=("$i"); i=$((i + 1)); fi
    done
    k=0
    [[ "${_CMD_WORDS[${opidx[0]:-0}]:-}" == -- ]] && k=1
    if ((${#opidx[@]} != k + 1)) || [[ "${_CMD_WORDS[${opidx[k]}]}" == -* ]]; then _CCW_BAD=1; return 0; fi
    k="${opidx[k]}"
    _ccm_dir_word "${_CMD_WORDS[k]}" "$k"
    if ((_CCM_DIRBAD)); then _CCW_BAD=1; return 0; fi
    op="$_CCM_DIRW"
    # CDPATH redirects a relative operand that is not `./x`, `../x`, `.` or `..`
    if [[ "$op" != /* && "$op" != ./* && "$op" != ../* && "$op" != . && "$op" != .. ]] \
        && { [[ -n "${CDPATH:-}" ]] || ((_CCW_CDPATH)); }; then _CCW_BAD=1; return 0; fi
    _ccm_step "$_CCW_CWD" "$_CCW_BAD"
    step="$_CCM_STEP"
    if [[ "/$step/" == *'/./'* || "/$step/" == *'/../'* ]]; then
        # under `set -P` links resolve first, so a `..` is no longer lexical
        if ((_CCW_PHYSICAL)) || [[ "$step" != /* ]]; then _CCW_BAD=1; return 0; fi
        _ccw_fold "$step"
        step="$_CCW_FOLDED"
    fi
    _CCW_CWD="$step" _CCW_BAD=$_CCM_STEPBAD _CCW_TENT=1
    # `cd X || exit`: a failed cd ends the list, so what follows `||` decides
    if ((_CMD_END & 256)); then _CCW_ORGUARD=1; fi
}

# _ccw_commit: the current `_CMD_WORDS` is a commit. Compose its directory with the walk's, and merge
# it into the answer for the whole command: a second commit that disagrees makes it unresolved.
_ccw_commit() {
    local dir="$COMMIT_COMMAND_GIT_DIR" unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED reason="${COMMIT_COMMAND_GIT_DIR_REASON:-}"
    if ((!unres && _CCW_ENV)); then unres=1 reason=env; fi
    if ((!unres && _CCW_SRC)); then unres=1 reason=sourced; fi
    if ((!unres && _CCW_STICKY)) && [[ "$dir" != /* ]]; then unres=1 reason=cd; fi
    # an absolute `-C` makes the working directory irrelevant: only a lost walk matters then
    if ((!unres && _CCW_DESYNC && _CCW_HASCD)); then unres=1 reason=cd; fi
    if ((!unres && _CCW_BAD)) && [[ "$dir" != /* ]]; then unres=1 reason=cd; fi
    # a function or loop body runs later than its place in the text, maybe after a later cd
    if ((!unres && _CCW_HASCD && (_CCW_FUNC || _CCW_LOOP))); then unres=1 reason=cd; fi
    if ((unres)); then dir=''
    elif [[ -z "$dir" ]]; then dir="$_CCW_CWD"
    elif [[ "$dir" != /* && -n "$_CCW_CWD" ]]; then dir="${_CCW_CWD%/}/$dir"; fi
    if ((_CCW_N == 0)); then
        _CCW_DIR="$dir" _CCW_UNRES=$unres _CCW_REASON="$reason"
    elif ((unres || _CCW_UNRES)); then
        _CCW_DIR='' _CCW_UNRES=1
        [[ -n "$_CCW_REASON" ]] || _CCW_REASON="$reason"
    elif [[ "$dir" != "$_CCW_DIR" ]]; then
        _CCW_DIR='' _CCW_UNRES=1 _CCW_REASON=multiple
    fi
    _CCW_N=$((_CCW_N + 1))
}

# _ccw_keyword WORD: compound-command bookkeeping for a command's first word.
_ccw_keyword() {
    case "$1" in
        '!') _CCW_NEG=1 ;;
        '{') _ccw_push g $((_CMD_PREV & 32 ? 1 : 0)) "$_CCW_FPEND"; _CCW_FPEND=0 ;;
        '}') _ccw_pop g $((_CMD_END & 96 ? 1 : 0)) ;;
        if) _CCW_CDEPTH=$((_CCW_CDEPTH + 1)) ;;
        while | until | for | select) _CCW_CDEPTH=$((_CCW_CDEPTH + 1)) _CCW_LOOP=$((_CCW_LOOP + 1)) ;;
        case)
            ((${#_CCW_FK[@]})) && _CCW_DESYNC=1   # its patterns' `)` would pop an open subshell
            _CCW_CDEPTH=$((_CCW_CDEPTH + 1)) _CCW_CASE=$((_CCW_CASE + 1)) ;;
        function) _CCW_FPEND=1 ;;   # the next group is the function's body
    esac
    # the closers are tested apart: `esac)` and `fi)` are not valid case patterns
    if [[ "$1" == "fi" || "$1" == "done" || "$1" == "esac" ]] && ((_CCW_CDEPTH)); then _CCW_CDEPTH=$((_CCW_CDEPTH - 1)); fi
    if [[ "$1" == "done" ]] && ((_CCW_LOOP)); then _CCW_LOOP=$((_CCW_LOOP - 1)); fi
    if [[ "$1" == "esac" ]] && ((_CCW_CASE)); then _CCW_CASE=$((_CCW_CASE - 1)); fi
    return 0
}

# _ccw_redefines FIRST: from the TOKENIZED words of this command (quotes already read by the tokenizer,
# so a message that says `cd() edge` is one quoted word and defines nothing), sets `_CCW_REDEF` when it
# redefines cd, pushd, popd or exit: `cd() {`, `cd () {`, `function cd`, `alias cd=..`, `enable -n`. From
# here on every cd and `|| exit` is unreadable. A definition after the cd cannot move it, and a function
# body defined earlier that cds is already a sticky taint.
_ccw_redefines() {
    local w names='^(cd|pushd|popd|exit)'
    case "$1" in
        function) [[ "${_CMD_WORDS[1]:-}" =~ ${names}([[:space:]]|\(|$) ]] && _CCW_REDEF=1 ;;
        alias) for w in "${_CMD_WORDS[@]:1}"; do [[ "$w" =~ ${names}= ]] && _CCW_REDEF=1; done ;;
        # any flag: -n disables a builtin, -f loads a replacement, -d removes one; plain `enable cd` is fine
        enable) for w in "${_CMD_WORDS[@]:1}"; do [[ "$w" == -* ]] && _CCW_REDEF=1; done ;;
        cd | pushd | popd | exit) [[ "${_CMD_WORDS[1]:-}" == '(' ]] && _CCW_REDEF=1 ;;   # `cd () {`
        *) [[ "$1" =~ ${names}\($ ]] && _CCW_REDEF=1 ;;   # `cd() {`
    esac
    return 0
}

# _ccw_peel: strip the leading `(` of the current `_CMD_WORDS` (`(cd`, `( cd`, `((x`), counting them in
# `_CCW_PEELED`. A quoted first character is no opener.
_ccw_peel() {
    local w rest
    _CCW_PEELED=0
    while ((${#_CMD_WORDS[@]})) && (( !(${_CMD_QLEAD[0]:-0} & 1) )) && [[ "${_CMD_WORDS[0]}" == '('* ]]; do
        w="${_CMD_WORDS[0]}"
        rest="${w#"${w%%[!(]*}"}"
        _CCW_PEELED=$((_CCW_PEELED + ${#w} - ${#rest}))
        if [[ -z "$rest" ]]; then
            _CMD_WORDS=("${_CMD_WORDS[@]:1}")
            _CMD_QLEAD=("${_CMD_QLEAD[@]:1}")
        else
            _CMD_WORDS[0]="$rest"
            break
        fi
    done
}

# _ccw_note: _for_each_command callback of the walk.
_ccw_note() {
    local w opens=0 first k lookup pend=$_CCW_FPEND defn=0
    local -a sw sq
    _ccm_note_suspect
    # leading `(` are subshell openers: `(cd /r && ..)`, `( cd /r )`, `((cd /r); ..)`
    _ccw_peel
    opens=$_CCW_PEELED
    # A command that starts a new and-or list: whatever the last cd left is tentative (it may have
    # failed and the commit then runs where it was), unless `|| exit` ended the list on failure.
    if ((${#_CMD_WORDS[@]} || opens)) && ((!(_CMD_PREV & 384))); then
        ((_CCW_TENT)) && _CCW_BAD=1
        _CCW_TENT=0 _CCW_LISTPURE=1
    fi
    for ((k = 0; k < opens; k++)); do
        ((_CCW_CASE)) && _CCW_DESYNC=1   # a `)` of a case pattern cannot be told from a subshell's
        _ccw_push p 0 "$_CCW_FPEND"
        _CCW_FPEND=0
    done
    _CCW_NEG=0
    first="${_CMD_WORDS[0]:-}"
    while [[ -n "$first" && " ! { } if then else elif while until do time " == *" $first "* ]]; do
        _ccw_keyword "$first"
        _CMD_WORDS=("${_CMD_WORDS[@]:1}")
        _CMD_QLEAD=("${_CMD_QLEAD[@]:1}")
        while [[ "$first" == time && "${_CMD_WORDS[0]:-}" == -* ]]; do   # `time -p (..)`
            _CMD_WORDS=("${_CMD_WORDS[@]:1}")
            _CMD_QLEAD=("${_CMD_QLEAD[@]:1}")
        done
        # an opener behind a keyword (`! (:)`, `time (:)`, `if (:)`) is counted so its `)` pops its own
        # frame, but it is a shape the walk does not model: desync, the commits after it are unresolved
        _ccw_peel
        for ((k = 0; k < _CCW_PEELED; k++)); do _CCW_DESYNC=1; _ccw_push p 0 0; done
        first="${_CMD_WORDS[0]:-}"
    done
    # a definition `f()` waits for its body: the next command must open it, or the walk lost track
    if ((pend && _CCW_FPEND && (${#_CMD_WORDS[@]} || opens))); then _CCW_DESYNC=1; _CCW_FPEND=0; fi
    [[ -n "$first" ]] && _ccw_keyword "$first"
    _ccw_redefines "$first"
    if [[ "$first" == function ]]; then
        # `function f { body; }`: the `{` is no first word, so open the body's frame here
        for ((k = 0; k < ${#_CMD_WORDS[@]}; k++)); do [[ "${_CMD_WORDS[k]}" == '{' ]] && break; done
        if ((k < ${#_CMD_WORDS[@]})); then
            _ccw_push g 0 1
            _CCW_FPEND=0
            _CMD_WORDS=("${_CMD_WORDS[@]:k+1}")
            _CMD_QLEAD=("${_CMD_QLEAD[@]:k+1}")
            first="${_CMD_WORDS[0]:-}"
        fi
    fi
    if ((${#_CMD_WORDS[@]})); then
        # The `)` boundary after `f(` / `function f (` closes the definition, no subshell. Any other word
        # ending in `(` (`arr=(`, `cd (`) has a `)` the walk would take for a subshell's: DESYNC.
        if ((${#_CMD_WORDS[@]} == 1)) && [[ "${_CMD_WORDS[0]}" =~ ^[^=[:space:]]+\($ ]] && ((_CMD_END == 16)); then
            _CCW_FPEND=1 defn=1
        elif [[ "$first" == function ]] && ((_CMD_END == 16)); then
            defn=1
        else
            for ((k = 0; k < ${#_CMD_WORDS[@]}; k++)); do
                (("${_CMD_QLEAD[k]:-0}" & 1)) && continue
                w="${_CMD_WORDS[k]//\$\(/}"
                w="${w//<\(/}" w="${w//>\(/}"   # `$(..)`, `$((..))`, `<(..)` and `>(..)` keep their own parens
                [[ "$w" == *'('* ]] && _CCW_DESYNC=1
            done
        fi
        if ((_CCW_ORGUARD)); then
            _CCW_ORGUARD=0
            # only a bare `exit` ends the shell: `return` errors at the top level of `bash -c` and goes
            # on, and `(exit 1)` leaves only its own subshell
            # and `cd X || exit &` / `| cat` run the whole list in a background job or a pipeline
            if [[ "$first" == exit ]] && ((!opens && !_CCW_REDEF && !(_CMD_END & 96))); then _CCW_TENT=0; else _CCW_BAD=1; fi
        fi
        # `cd /r && false || git commit`: a failed cd skips the middle command and `||` runs this one in
        # the old cwd. Only the bare `|| exit` guard right after the cd (handled above) clears it.
        if ((_CMD_PREV & 256 && _CCW_TENT)); then _CCW_BAD=1; fi
        # `builtin cd`, `command cd`, `time cd` are a cd all the same: read past them for the dispatch
        sw=("${_CMD_WORDS[@]}") sq=("${_CMD_QLEAD[@]}")
        # leading `NAME=value` words are an environment for the command behind them (`CDPATH=/x cd app`)
        while ((${#_CMD_WORDS[@]} > 1)) && [[ "$first" =~ $_CCM_ASSIGN_RE ]]; do
            _CMD_WORDS=("${_CMD_WORDS[@]:1}")
            _CMD_QLEAD=("${_CMD_QLEAD[@]:1}")
            first="${_CMD_WORDS[0]}"
        done
        lookup=0
        while [[ "$first" == builtin || "$first" == command || "$first" == time ]]; do
            _CMD_WORDS=("${_CMD_WORDS[@]:1}")
            _CMD_QLEAD=("${_CMD_QLEAD[@]:1}")
            while [[ "${_CMD_WORDS[0]:-}" == -* ]]; do
                [[ "$first" == command && "${_CMD_WORDS[0]}" == *[vV]* ]] && lookup=1   # `command -v cd` only looks it up
                _CMD_WORDS=("${_CMD_WORDS[@]:1}")
                _CMD_QLEAD=("${_CMD_QLEAD[@]:1}")
            done
            first="${_CMD_WORDS[0]:-}"
        done
        ((lookup)) && first=''
        _ccw_redefines "$first"   # again: `command enable -n cd`, `FOO=1 alias cd=x` hide it behind a prefix
        # a function body runs wherever the function is CALLED: after it, no later absolute cd can say
        # where that was, so the taint is sticky (only an absolute -C on the commit escapes it)
        case "$first" in
            cd | pushd | popd | eval | source | .) ((_CCW_FUNC)) && _CCW_STICKY=1 ;;
        esac
        case "$first" in
            cd) _ccw_cd ;;
            pushd | popd) _CCW_SEEN=1 _CCW_BAD=1 ;;
            eval | source | .) _CCW_SEEN=1 _CCW_BAD=1 _CCW_SRC=1 ;;   # unreadable: may cd or export anything
            export | declare | typeset | readonly | local)
                [[ " ${_CMD_WORDS[*]} " =~ \ (-[a-zA-Z]*\ )*GIT_(DIR|WORK_TREE|INDEX_FILE)(\+?=|\ ) ]] && _CCW_ENV=1
                [[ " ${_CMD_WORDS[*]} " =~ \ (-[a-zA-Z]*\ )*CDPATH(=|\ ) ]] && _CCW_CDPATH=1 ;;
            GIT_DIR=* | GIT_WORK_TREE=* | GIT_INDEX_FILE=* | GIT_DIR+=* | GIT_WORK_TREE+=* | GIT_INDEX_FILE+=*)
                # a bare assignment sets nothing git sees until an `export`: read it as one
                ((${#_CMD_WORDS[@]} == 1)) && _CCW_ENV=1 ;;
        esac
        [[ "$first" == cd ]] || _CCW_LISTPURE=0
        _CMD_WORDS=("${sw[@]}") _CMD_QLEAD=("${sq[@]}")
        if _words_invoke_commit; then
            _ccw_commit
        else
            # a `commit` word in a command the matcher does not read as a commit: a commit the walk
            # cannot place, so its answer cannot be trusted over the matcher's
            for w in "${_CMD_WORDS[@]}"; do [[ "$w" == commit ]] && _CCW_STRAY=1; done
        fi
    fi
    if ((_CMD_END == 16 && !defn)); then _ccw_pop p 0; fi
}

# _ccm_walk_commits COMMAND
# Re-reads COMMAND commit by commit when it can matter (a cd, an exported git variable, a quote or
# backslash that may hide a second commit, or more than one commit), and composes the answer. It never
# turns an unresolved answer into a resolved one. A walk that finds no commit although a cd or an
# exported variable is there cannot vouch for the answer: it is unresolved.
_ccm_walk_commits() {
    local text="$1" stripped none="${1//commit/}" saved_dir="$COMMIT_COMMAND_GIT_DIR"
    local saved_unres=$COMMIT_COMMAND_GIT_DIR_UNRESOLVED saved_reason="${COMMIT_COMMAND_GIT_DIR_REASON:-}"
    [[ "$text" =~ $_CCM_SHAPE_RE || "$text" == *cd* || "$text" == *pushd* || "$text" == *popd* || "$text" == *GIT_* || "$text" == *[\\\"\']* \
        || "$text" == *eval* || "$text" == *source* || "$text" == '. '* || "$text" == *[\;\&\|\ ]'. '* ]] \
        || ((${#text} - ${#none} > 6)) || return 0
    stripped="$(printf '%s' "$text" | _strip_heredoc_bodies)"
    _CCW_FK=() _CCW_FC=() _CCW_FB=() _CCW_FT=() _CCW_FS=() _CCW_FF=()
    _CCW_REDEF=0 _CCW_SRC=0 _CCW_STICKY=0
    _CCW_LOOP=0 _CCW_FPEND=0 _CCW_NEG=0 _CCW_HASCD=0 _CCW_STRAY=0
    _CCW_CWD='' _CCW_BAD=0 _CCW_TENT=0 _CCW_LISTPURE=1 _CCW_ORGUARD=0 _CCW_CDEPTH=0 _CCW_CASE=0 _CCW_FUNC=0
    _CCW_DESYNC=0 _CCW_SEEN=0 _CCW_ENV=0 _CCW_CDPATH=0 _CCW_PHYSICAL=0 _CCW_N=0 _CCW_DIR='' _CCW_UNRES=0 _CCW_REASON=''
    [[ "$stripped" == *CDPATH* || "$stripped" == *cdable_vars* ]] && _CCW_CDPATH=1
    # a function or alias named like a builtin the walk reads (`cd() { :; }`, `function exit {`, `alias cd=`)
    [[ "$stripped" == *cd* || "$stripped" == *pushd* || "$stripped" == *popd* || "$stripped" == *GIT_* ]] && _CCW_HASCD=1
    [[ "$stripped" =~ set[[:space:]]+-[a-zA-Z]*P || "$stripped" == *physical* ]] && _CCW_PHYSICAL=1
    _for_each_command "$stripped" _ccw_note
    if ((_CCW_N)); then
        if ((saved_unres && !_CCW_UNRES)); then
            # the matcher's own reading could not name the directory, and the walk must not undo that
            COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON="$saved_reason"
        elif ((!saved_unres && !_CCW_UNRES && !_CCW_SEEN)) && [[ "$_CCW_DIR" != "$saved_dir" ]]; then
            # no cd moved anything, yet the two readings name different directories: a commit one of
            # them does not see
            COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON=multiple
        else
            COMMIT_COMMAND_GIT_DIR="$_CCW_DIR" COMMIT_COMMAND_GIT_DIR_UNRESOLVED=$_CCW_UNRES COMMIT_COMMAND_GIT_DIR_REASON="$_CCW_REASON"
        fi
        # a walk that lost its place (desync, or a frame still open at the end) vouches for nothing
        if ((_CCW_HASCD && (_CCW_DESYNC || ${#_CCW_FK[@]}) && !COMMIT_COMMAND_GIT_DIR_UNRESOLVED)); then
            COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON="cd"
        fi
        if ((_CCW_STRAY && !COMMIT_COMMAND_GIT_DIR_UNRESOLVED)); then
            COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON="stray"
        fi
    elif ((_CCW_SEEN || _CCW_ENV)); then
        COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1
        if ((_CCW_ENV)); then COMMIT_COMMAND_GIT_DIR_REASON="env"
        elif ((_CCW_SRC)); then COMMIT_COMMAND_GIT_DIR_REASON="sourced"
        else COMMIT_COMMAND_GIT_DIR_REASON="cd"; fi
    else
        COMMIT_COMMAND_GIT_DIR="$saved_dir" COMMIT_COMMAND_GIT_DIR_UNRESOLVED=$saved_unres COMMIT_COMMAND_GIT_DIR_REASON="$saved_reason"
    fi
    return 0
}

# --- fail-closed families (#1186) ----------------------------------------------------------------
#
# Shapes the matcher cannot read reliably are not parsed one by one: each family below marks the
# commit unresolved (or, when nothing else saw a commit, counts the command as one). A guard that sees
# `unresolved` blocks instead of scanning the wrong repository.
#   substitution  a `$(..)` / `<(..)` / `>(..)` / backtick body holds a commit, however it is quoted
#   wrapper       `bash|sh|su|sg|.. -c STRING` / `eval` with git and commit in the text
#   function      `function NAME {` / `coproc NAME {` with git and commit in the text
#   config        git config injected by env, `-c`, `--config-env` or `git config` ahead of the commit
#   shape         a command word from an expansion (`$C /x`), `trap` / `mapfile` / `readarray` / `shopt`
#                 / `.` / `source` / `eval`, `export $(..)`, a bare multi-assignment of GIT_*, a
#                 redefined `git`: any of them may move the commit anywhere
# ponytail: a single-quoted span is blanked with one sed before the substitution scan, so an
# apostrophe inside a double-quoted message can hide a substitution after it. The wrapper and
# function families run only when no commit was found, and read the dequoted text: a mention of
# `sh -c 'git commit'` in an argument over-blocks (fail closed), never lets one through.
_CCM_SUSPECT=''
_CCM_SHELLS=' sh bash dash zsh ksh ash csh tcsh fish su sg runuser '
# Variables assigned a directory-changing word earlier in the command (`C=cd; $C /x`), and whether a
# commit was already seen: git config set AFTER the commit cannot move it (see _ccm_note_suspect).
_CCM_CDVARS=' ' _CCM_COMMIT_SEEN=0
_CCM_TOOL_VARS='^(PYTHON[0-9]*|PY|EDITOR|VISUAL|PAGER|BROWSER|SHELL|NODE|RUBY|PERL|MAKE|CC|CXX|GIT|BASH|SH|PIP|NPM|CARGO|GO|JAVA|DOCKER)$'

# _ccm_cfg_word W: true when the word injects git config that can move a commit: a GIT_CONFIG_* /
# GIT_COMMON_DIR / GIT_OBJECT_DIRECTORY assignment, --config-env, or a config KEY (whole token, optionally
# glued to -c and followed by =value) of core.worktree, core.hooksPath, include.path, includeIf.*.
_ccm_cfg_word() {
    local k="$1"
    case "$k" in
        GIT_CONFIG*=* | GIT_COMMON_DIR=* | GIT_OBJECT_DIRECTORY=* | GIT_ALTERNATE_OBJECT_DIRECTORIES=* | --config-env | --config-env=*) return 0 ;;
        -c?*) k="${k#-c}" ;;
    esac
    k="${k%%=*}" k="${k,,}"
    [[ "$k" == core.worktree || "$k" == core.hookspath || "$k" == include.path || "$k" == includeif.* ]]
}

# _ccm_cfg_in WORDS...: true when any of WORDS is a _ccm_cfg_word.
_ccm_cfg_in() {
    local w
    for w in "$@"; do _ccm_cfg_word "$w" && return 0; done
    return 1
}

# the shapes above a walk or a pass over the commands must look at (see _ccm_walk_commits)
_CCM_SHAPE_RE='trap|mapfile|readarray|shopt|GIT_CONFIG|GIT_COMMON_DIR|GIT_OBJECT_DIRECTORY|config-env|core\.|include|hooksPath|export|declare|typeset|readonly|local|git[[:space:]]*\(\)|(^|[[:space:];&|(])[.][[:space:]]|[$]'

# _ccm_note_suspect: one simple command of `_CMD_WORDS`; sets `_CCM_SUSPECT` to `config` or `shape`,
# or `stray` for a command that holds git ... commit behind an expansion without being read as one.
_ccm_note_suspect() {
    local n=${#_CMD_WORDS[@]} hi=0 head i pre='' c=-1 g=-1 w vn
    ((n)) || return 0
    while ((hi < n)) && [[ "${_CMD_WORDS[hi]}" =~ $_CCM_ASSIGN_RE ]]; do hi=$((hi + 1)); done
    head="${_CMD_WORDS[hi]:-}"
    head="${head#"${head%%[!(]*}"}"   # a `(` glued to the command word
    local -a sw=("${_CMD_WORDS[@]}") sq=("${_CMD_QLEAD[@]}")   # _words_invoke_commit peels a `(` off a word
    local sd="$COMMIT_COMMAND_GIT_DIR" su="$COMMIT_COMMAND_GIT_DIR_UNRESOLVED" sr="${COMMIT_COMMAND_GIT_DIR_REASON:-}" isc=0
    [[ "${_CMD_WORDS[*]}" == *commit* ]] && _words_invoke_commit && isc=1   # latency: most commands name no commit
    local from=0
    ((isc)) && from=$_COMMIT_ARGS_FROM
    _CMD_WORDS=("${sw[@]}") _CMD_QLEAD=("${sq[@]}")
    COMMIT_COMMAND_GIT_DIR="$sd" COMMIT_COMMAND_GIT_DIR_UNRESOLVED="$su" COMMIT_COMMAND_GIT_DIR_REASON="$sr"
    if ((isc)); then
        _CCM_COMMIT_SEEN=1
        _ccm_cfg_in "${sw[@]:0:from}" && _CCM_SUSPECT=config
        return 0
    fi
    # an expanded command word taints only when it can be a directory change (#1186 review): a variable
    # assigned cd/pushd/popd/./source earlier in the command, or an unseen value with ONE argument that is
    # no option (`$C repo`, `$C /x`) unless the variable is a tool by name. `$PYTHON -m pytest`,
    # `$EDITOR file` and `"$VENV/bin/python" x.py` stay resolved.
    if ((hi < n && ("${_CMD_QLEAD[hi]:-0}" & 10))) && [[ "$head" == *'$'* ]]; then
        vn=''
        [[ "$head" =~ ^\"?\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?\"?$ ]] && vn="${BASH_REMATCH[1]}"
        if [[ -n "$vn" && "$_CCM_CDVARS" == *" $vn "* ]]; then
            _CCM_SUSPECT=${_CCM_SUSPECT:-shape}
        elif ((n - hi == 2)) && [[ "$head" != */* && ! "$vn" =~ $_CCM_TOOL_VARS ]] \
            && [[ "${_CMD_WORDS[hi + 1]}" != -* || "${_CMD_WORDS[hi + 1]}" == - ]]; then
            _CCM_SUSPECT=${_CCM_SUSPECT:-shape}
        fi
    fi
    # `NAME=cd` bare, exported or declared, `printf -v NAME cd`: remember it for a later `$NAME`
    # (`read NAME` takes its value from input this reading cannot see: the one-argument rule above covers it)
    for ((i = 0; i < n; i++)); do
        w="${_CMD_WORDS[i]}"
        case "${w#*=}" in
            cd | pushd | popd | . | source | eval) [[ "$w" == [A-Za-z_]*=* ]] && _CCM_CDVARS+="${w%%=*} " ;;
        esac
    done
    if [[ "$head" == printf && "${_CMD_WORDS[hi + 1]:-}" == -v ]]; then
        case "${_CMD_WORDS[hi + 3]:-}" in cd | pushd | popd | . | source | eval) _CCM_CDVARS+="${_CMD_WORDS[hi + 2]:-} " ;; esac
    fi
    # `bash|sh|su|sg ... -c STRING` behind prefix words and options: the STRING runs a commit this reading
    # never opens (an argument-position mention, `echo su -c ..`, stops at its first non-prefix word)
    local j=$hi base
    while ((j < n)); do
        w="${_CMD_WORDS[j]}" base="${w##*/}"
        if [[ " $_CCM_SHELLS " == *" $base "* ]]; then
            for ((i = j + 1; i < n; i++)); do
                [[ "${_CMD_WORDS[i]}" =~ ^(-[A-Za-z]*c|--command) && "${_CMD_WORDS[*]:j+1}" == *commit* ]] && _CCM_SUSPECT=wrapper
            done
            break
        elif [[ "$w" == -* ]]; then :   # ponytail: an option is read as value-less; `sudo -u bob sh -c` is the unwrap path's
        elif [[ "$_CCM_PFX_WORDS" == *" $base "* || "$w" =~ ^[0-9]+$ || "$w" =~ $_CCM_ASSIGN_RE ]]; then :
        else break; fi
        j=$((j + 1))
    done
    case "$head" in
        function | coproc) _CCM_SUSPECT=${_CCM_SUSPECT:-stray} ;;
        eval) _CCM_SUSPECT=${_CCM_SUSPECT:-stray} ;;
    esac
    case "$head" in
        trap | mapfile | readarray | . | source | eval) _CCM_SUSPECT=${_CCM_SUSPECT:-shape} ;;
        shopt) [[ " ${_CMD_WORDS[*]} " == *lastpipe* ]] && _CCM_SUSPECT=${_CCM_SUSPECT:-shape} ;;
        export | declare | typeset | local | readonly)
            for ((i = hi + 1; i < n; i++)); do
                (("${_CMD_QLEAD[i]:-0}" & 8)) && [[ "${_CMD_WORDS[i]}" == *'$'* ]] && _CCM_SUSPECT=${_CCM_SUSPECT:-shape}
            done ;;
    esac
    if ((hi == n && n > 1)) && [[ " ${_CMD_WORDS[*]} " == *' GIT_'* ]]; then _CCM_SUSPECT=${_CCM_SUSPECT:-shape}; fi
    # git config that runs BEFORE the commit (`git config core.worktree /w && git commit`), and GIT_CONFIG_*
    # style assignments that persist (bare, or exported); one after the commit moves nothing
    if ((!_CCM_COMMIT_SEEN)); then
        if [[ "$head" == export || "$head" == declare || "$head" == typeset || "$head" == readonly || "$head" == local ]] \
            || ((hi == n)); then
            _ccm_cfg_in "${_CMD_WORDS[@]}" && _CCM_SUSPECT=config
        elif [[ "$head" == git ]]; then
            for ((i = hi + 1; i < n; i++)); do
                [[ "${_CMD_WORDS[i]}" == config ]] || continue
                _ccm_cfg_in "${_CMD_WORDS[@]:i+1}" && _CCM_SUSPECT=config
                break
            done
        fi
    fi
    # git ... commit behind an expansion (`env $OPT /tmp git commit`, `git $'a' -C $Y commit`)
    for ((i = 0; i < n; i++)); do
        w="${_CMD_WORDS[i]}"
        if ((g < 0)) && [[ "${w##*/}" == git ]]; then g=$i
        elif ((g >= 0 && c < 0)) && [[ "$w" == commit ]]; then c=$i; fi
    done
    if ((g >= 0 && c > g)); then
        for ((i = 0; i < c; i++)); do
            (("${_CMD_QLEAD[i]:-0}" & 10)) && [[ "${_CMD_WORDS[i]}" == *'$'* ]] && _CCM_SUSPECT=stray
        done
    fi
    return 0
}

# _ccm_subst_commit TEXT: true when a substitution body of TEXT holds a git commit.
_ccm_subst_commit() {
    local t="$1" k m rest pre pos
    _ccm_mask_squotes "$t"
    k="$_CCM_MASK"
    while [[ "$k" =~ (\$\(|\<\(|\>\() ]]; do
        m="${BASH_REMATCH[0]}"
        pre="${k%%"$m"*}" pos=$((${#pre} + 2))
        rest="${t:pos}"
        if _ccm_close_subst "$rest"; then _ccm_has_commit_in "$_CCM_SUB_INNER" && return 0; fi
        t="$rest" k="${k:pos}"
    done
    t="$1" k="$_CCM_MASK"
    while [[ "$k" == *'`'*'`'* ]]; do
        pre="${k%%'`'*}" pos=$((${#pre} + 1))
        rest="${k:pos}"
        m="${rest%%'`'*}"
        _ccm_has_commit_in "${t:pos:${#m}}" && return 0
        t="${t:pos + ${#m} + 1}" k="${rest:${#m} + 1}"
    done
    return 1
}

# _ccm_mask_squotes TEXT: sets `_CCM_MASK` to TEXT with every character inside a '..' span (one outside
# double quotes) replaced by `_`, so a `$(` inside single quotes is never a substitution while the text
# around it, and the quoted operands of a real substitution, keep their place and length.
_ccm_mask_squotes() {
    local t="$1" n=${#1} j=0 c q='' mk=''
    while ((j < n)); do
        c="${t:j:1}"
        if [[ "$q" == "'" ]]; then
            if [[ "$c" == "'" ]]; then q='' mk+="$c"; else mk+=_; fi
        elif [[ "$q" == '"' ]]; then
            if [[ "$c" == "\\" ]]; then mk+="${t:j:2}"; j=$((j + 2)); continue; fi
            [[ "$c" == '"' ]] && q=''
            mk+="$c"
        else
            case "$c" in
                "'" | '"') q="$c" ;;
                \\) mk+="${t:j:2}"; j=$((j + 2)); continue ;;
            esac
            mk+="$c"
        fi
        j=$((j + 1))
    done
    _CCM_MASK="$mk"
}

# _ccm_fail_closed TEXT HIT
# Return 0 when TEXT must count as a git commit, after marking it unresolved where a family above
# applies. HIT is 1 when the matcher already found a commit (its answer then only ever loses its
# resolution), 0 when it found none (a family may still find one).
_ccm_fail_closed() {
    local text="$1" hit="$2" stripped D why=''
    [[ "$text" == *git* ]] || { ((hit)); return; }
    ((hit && COMMIT_COMMAND_GIT_DIR_UNRESOLVED)) && return 0   # already unresolved, with its own reason
    stripped="$(printf '%s' "$text" | _strip_heredoc_bodies)"
    D="${stripped//[\\\"\']/}"
    if [[ "$D" == *commit* && ( "$stripped" == *'$('* || "$stripped" == *'`'* || "$stripped" == *'<('* || "$stripped" == *'>('* ) ]] \
        && _ccm_subst_commit "$stripped"; then
        why=substitution
    elif ((!hit)) && [[ "$D" == *git*commit* ]]; then
        _CCM_SUSPECT='' _CCM_CDVARS=' ' _CCM_COMMIT_SEEN=0
        _for_each_command "$stripped" _ccm_note_suspect
        case "$_CCM_SUSPECT" in
            wrapper) why=wrapper ;;
            stray) why=shape ;;
        esac
    elif ((hit)) && [[ "$stripped" =~ (^|[^[:alnum:]_./-])(function[[:space:]]+)?git[[:space:]]*\(\) ]]; then
        why=shape   # `git() { command git -C /o "$@"; }` redefines the binary the commit then runs
    elif ((hit)) && [[ "$_CCM_SUSPECT" == config || "$_CCM_SUSPECT" == shape || "$_CCM_SUSPECT" == wrapper ]]; then
        why="$_CCM_SUSPECT"
    fi
    [[ -n "$why" ]] || { ((hit)); return; }
    # shellcheck disable=SC2034  # read by the hooks that source this file
    COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON="$why"
    return 0
}

# command_has_git_commit COMMAND
# Return 0 if any segment of COMMAND (split on &&, ||, ; and |) is a git-commit invocation;
# return 1 otherwise. On a match, COMMIT_COMMAND_GIT_DIR holds that invocation's `-C` directory
# (empty when it has none).
# Two readings, a hit on EITHER counts: the text as written, and the text with every `\<NL>`
# joined. Over-reading is the safe direction for a guard (see _join_continuations).
command_has_git_commit() {
    _CCM_SUSPECT='' _CCM_CDVARS=' ' _CCM_COMMIT_SEEN=0
    if ! _command_has_git_commit "$1"; then _ccm_fail_closed "$1" 0; return; fi
    # A commit inside a `-c` string runs under the OUTER command's directory (`env -C /r flock l -c
    # '..'`, `GIT_DIR=/o su -c '..'`), which the opened-up text no longer carries. One answer is published
    # for the whole command, so it is not nameable here whichever commit came first (`git -C /a commit;
    # su -c 'git commit'`), and a guard must fail closed (#1177). A commit only the opened-up reading
    # sees (`cd /r && FOO=$(git commit ..)`) has lost the `cd` and prefix words before it the same way.
    if ((COMMIT_COMMAND_GIT_DIR_UNRESOLVED)); then return 0; fi
    # shellcheck disable=SC2034  # read by the hooks that source this file
    if ((_CCM_CMD_UNWRAP_C)); then
        COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON=wrapper
    elif ((_CCM_UNWRAP_HIT)); then
        COMMIT_COMMAND_GIT_DIR='' COMMIT_COMMAND_GIT_DIR_UNRESOLVED=1 COMMIT_COMMAND_GIT_DIR_REASON=substitution
    else
        _ccm_walk_commits "$1"
        _ccm_fail_closed "$1" 1
    fi
    return 0
}

_command_has_git_commit() {
    local command="$1" segment reading joined
    joined="$(printf '%s' "$command" | _join_continuations)"

    # Cleared per call so a previous match's directory can never leak into a later one.
    # shellcheck disable=SC2034  # read by the hooks that source this file, invisible to shellcheck
    COMMIT_COMMAND_GIT_DIR=""
    # 1 when the matched commit runs somewhere the matcher cannot name (an expansion in a `-C` word, an
    # absolute GIT_DIR, a sudo chroot): COMMIT_COMMAND_GIT_DIR is then empty but is NOT the cwd.
    # shellcheck disable=SC2034  # read by the hooks that source this file
    COMMIT_COMMAND_GIT_DIR_UNRESOLVED=0
    # Why: `chroot` (sudo -R), `gitdir` (GIT_DIR / --git-dir), `prefix` (an unquoted expansion among the
    # git / wrapper options), `split` (an env -S value env reads differently), else `expansion` (the
    # shell would expand a word of the -C target). When several apply the first of those wins.
    # shellcheck disable=SC2034  # read by the hooks that source this file
    COMMIT_COMMAND_GIT_DIR_REASON=''
    # The last two readings turn the clobber redirect `>|` into `>` (#1158): the `|` of `>|f git
    # commit` is no pipe, but the split below cannot tell. Added to the others, never instead.
    # They also rewrite `>|` inside quotes: fine for this yes/no answer, never reuse them for
    # message extraction.
    local -a readings=("$command" "$joined")
    local unwrapped stripped
    # heredoc bodies are data: a `su -c '..'` line in a commit message must not open a wrapper
    stripped="$(printf '%s' "$command" | _strip_heredoc_bodies)"
    _unwrap_exec "$stripped"
    unwrapped="$_CCM_UNWRAPPED" _CCM_CMD_UNWRAP_C=$_CCM_UNWRAP_C _CCM_UNWRAP_HIT=0   # read by command_has_git_commit
    if [[ "$command" == *'>|'* || "$joined" == *'>|'* ]]; then
        readings+=("${command//>|/>}" "${joined//>|/>}")
    fi
    for reading in "${readings[@]}"; do
        _ccm_reading_hits "$reading" && return 0
    done

    # The quote-aware split reader, which knows a `>|` from a pipe by what the tokenizer saw (the
    # rewrites above cannot tell `a\>|` from `>|`), and a `)` that ends a command (`case x in p) git
    # commit;; esac`, `f() { git commit; }`, #1177) from a quoted one. It reads every character, so
    # only text that names a commit at all, and without heredoc bodies, which are data.
    [[ "$stripped" == *commit* || "$stripped" == *[\\\"\']* ]] || return 1
    _CCM_HIT=0
    _for_each_command "$stripped" _note_commit_hit
    ((_CCM_HIT)) && return 0

    # Last, the opened-up reading: a hit only here is a commit whose context the rewrite cut off.
    [[ "$unwrapped" != "$stripped" ]] && _ccm_reading_hits "$unwrapped" && _CCM_UNWRAP_HIT=1 && return 0
    # The unwrap already found a commit in a -c string with the quote-aware reader (a `case` arm,
    # a function body), which the line reader above cannot split: it is a commit all the same.
    ((_CCM_CMD_UNWRAP_C)) && return 0
    return 1
}

# _ccm_reading_hits TEXT: true when a segment of TEXT, split on the shell's list operators, is a commit.
_ccm_reading_hits() {
    local segment
    while IFS= read -r segment; do
        _segment_invokes_commit "$segment" && return 0
    done <<< "$(printf '%s' "$1" | sed -E 's/(&&|\|\||\|&|;|\|)/\n/g')"
    return 1
}

_note_commit_hit() { _words_invoke_commit && _CCM_HIT=1; return 0; }

# --- inline `-m` messages and script bodies (dotfiles-linux-dev#961) -----------------------------
#
# commit_body_wrap.sh and commit_title_length_guard.sh were blind to two shapes that still reach
# gitlint's B1/T1 after the whole pre-commit gate: a `git commit -m <title> -m <long body>` (more
# than one -m) and a commit run inside `bash <file>.sh`, where the PreToolUse payload is just
# `bash <file>` and never matches the segment anchor above.

_MSG_SEP=$'\x1f'

# _for_each_command COMMAND CALLBACK
# Tokenize COMMAND once with the quote-aware split mode and call CALLBACK with `_CMD_WORDS` set to
# each simple command in turn. Quoted `;`/`&`/`|` never split, and nothing is evaluated.
_for_each_command() {
    local w cb="$2" i soft=" " prev_bflag=0
    local -a all piece_words=() piece_len=() piece_ql=()
    _CMD_WORDS=()
    _CMD_QLEAD=()
    _tokenize_segment "$1" split
    all=("${_SEGMENT_WORDS[@]:-}" "$_BOUNDARY")
    for i in ${_SEGMENT_SOFT[@]+"${_SEGMENT_SOFT[@]}"}; do soft+="$i "; done
    for i in "${!all[@]}"; do
        w="${all[i]}"
        if [[ "$w" != "$_BOUNDARY" ]]; then
            _CMD_WORDS+=("$w")
            _CMD_QLEAD+=("${_SEGMENT_QLEAD[i]:-0}")
            continue
        fi
        piece_words+=(${_CMD_WORDS[@]+"${_CMD_WORDS[@]}"})
        piece_ql+=(${_CMD_QLEAD[@]+"${_CMD_QLEAD[@]}"})
        piece_len+=("${#_CMD_WORDS[@]}")
        _CMD_WORDS=()
        _CMD_QLEAD=()
        # A cut at `>|` is no command boundary (#1158): keep gathering. The group fires, in source
        # order and once, at its first real boundary.
        [[ "$soft" == *" $i "* ]] && continue
        # What ended this command and what ended the one before it (see the boundary flags in the tokenizer)
        _CMD_END="${_SEGMENT_QLEAD[i]:-0}" _CMD_PREV=$prev_bflag
        prev_bflag=$_CMD_END
        _fire_group "$cb"
        piece_words=()
        piece_ql=()
        piece_len=()
    done
}

# _fire_group CALLBACK
# Fire CALLBACK for the commands held in the caller's `piece_words` / `piece_len` (the pieces one
# command was cut into at `>|`). Put back together with their `|`, they are ONE command; when that
# is a `git commit` it fires once and the pieces do not. Otherwise each piece fires as before, so
# whatever the callbacks saw before the rejoining they still see (#1158). The cut positions are
# word indexes kept out of band, so no byte of the input can collide with them.
_fire_group() {
    local cb="$1" k off=0 saved_dir="$COMMIT_COMMAND_GIT_DIR"
    local -a joined=() joined_ql=()
    if ((${#piece_len[@]} > 1)); then
        for ((k = 0; k < ${#piece_len[@]}; k++)); do
            joined+=(${piece_words[@]+"${piece_words[@]:off:piece_len[k]}"})
            joined_ql+=(${piece_ql[@]+"${piece_ql[@]:off:piece_len[k]}"})
            off=$((off + piece_len[k]))
            if ((k + 1 < ${#piece_len[@]} && piece_len[k] > 0)); then joined[${#joined[@]} - 1]+="|"; fi
        done
        _CMD_WORDS=(${joined[@]+"${joined[@]}"})
        _CMD_QLEAD=(${joined_ql[@]+"${joined_ql[@]}"})
        if _words_invoke_commit; then
            COMMIT_COMMAND_GIT_DIR="$saved_dir"
            "$cb"
            _CMD_WORDS=()
            _CMD_QLEAD=()
            return 0
        fi
        COMMIT_COMMAND_GIT_DIR="$saved_dir"
    fi
    off=0
    for ((k = 0; k < ${#piece_len[@]}; k++)); do
        _CMD_WORDS=(${piece_words[@]+"${piece_words[@]:off:piece_len[k]}"})
        _CMD_QLEAD=(${piece_ql[@]+"${piece_ql[@]:off:piece_len[k]}"})
        off=$((off + piece_len[k]))
        "$cb"
    done
    _CMD_WORDS=()
    _CMD_QLEAD=()
}

# command_has_cd COMMAND
# Return 0 if any simple command of COMMAND is `cd` or `pushd`: a relative path in it can no longer
# be trusted to resolve against the hook's own working directory, so callers fail open.
command_has_cd() {
    _HAS_CD=0
    _note_cd() { [[ "${_CMD_WORDS[0]:-}" == "cd" || "${_CMD_WORDS[0]:-}" == "pushd" ]] && _HAS_CD=1; return 0; }
    _for_each_command "$1" _note_cd
    ((_HAS_CD))
}

# commit_cd_dir COMMAND
# Sets COMMIT_CD_OK=1 and COMMIT_CD_DIR to the directory a lone `cd <absolute literal path>` moves
# into BEFORE the commit (empty when no cd precedes it). COMMIT_CD_OK=0 when the working directory
# cannot be known statically: several cds, a relative or expanded path, `cd -`, or a cd between two
# commits. A cd AFTER the last commit cannot change where it ran and is ignored; heredoc bodies are
# data and never scanned.
commit_cd_dir() {
    local saved_dir="$COMMIT_COMMAND_GIT_DIR"
    COMMIT_CD_DIR=''
    COMMIT_CD_OK=1
    _CD_SEEN_COMMIT=0
    _CD_LATE=0
    _note_cd_dir() {
        local first="${_CMD_WORDS[0]:-}" target="${_CMD_WORDS[1]:-}"
        if [[ "$first" != "cd" && "$first" != "pushd" ]]; then
            if _words_invoke_commit; then
                _CD_SEEN_COMMIT=1
                # shellcheck disable=SC2034  # read by the hooks that source this file
                ((_CD_LATE)) && COMMIT_CD_OK=0
            fi
            return 0
        fi
        if ((_CD_SEEN_COMMIT)); then _CD_LATE=1; return 0; fi
        if [[ -n "$COMMIT_CD_DIR" || "$first" == pushd || ${#_CMD_WORDS[@]} -ne 2 \
              || "$target" != /* || "$target" == *'$'* || "$target" == *'`'* ]]; then
            # shellcheck disable=SC2034  # read by the hooks that source this file
            COMMIT_CD_OK=0
        else
            COMMIT_CD_DIR="$target"
        fi
    }
    _for_each_command "$(printf '%s' "$1" | _strip_heredoc_bodies)" _note_cd_dir
    COMMIT_COMMAND_GIT_DIR="$saved_dir"
}

# _strip_heredoc_bodies [FILE]
# Print FILE (or stdin) without the lines between a `<<TAG` opener and its closing TAG (opener line
# kept). The delimiter is any run of characters git/the shell would accept, digits-only included.
_strip_heredoc_bodies() {
    # Quote-aware (#1147): a `<<` inside '..', "..", $'..', $"..", after a backslash or in a #comment
    # is not an opener. Quote state carries across lines. $'..' is its own state ("A"): there a
    # backslash escapes the next char, so `\'` does not close it. Fail closed: a quote still open at
    # end of input means the scan cannot be trusted (a desync may have invented an opener), so the
    # WHOLE input is printed unstripped and the guards read MORE text, never less. The accepted
    # cost: a legitimate heredoc body read as commands can over-block (#1158's fail-closed cases).
    # $(..) (#1148 review): inside it quoting restarts at the top level, so `"$(cat <<EOF` still
    # opens a heredoc; push/pop save the enclosing quote state and the paren depth. `$((..))` is
    # arithmetic (ar): its `<<` is a shift, never an opener. An unbalanced `$(` fails closed too.
    awk '
        function push(i) {
            depth++; sq[depth] = q; spd[depth] = pd; sar[depth] = ar
            q = ""; pd = 1; ar = (substr($0, i + 2, 1) == "(")
        }
        function pop() { q = sq[depth]; pd = spd[depth]; ar = sar[depth]; depth-- }
        # Delimiter word with bash quote removal (#1152): <<"E"OF and <<E"OF" both mean EOF. An
        # unterminated quote cannot be read confidently: dbad fails the whole input closed.
        function delim(s,   n, k, ch, t, e, m, cm, nx) {
            n = length(s); k = 1; t = ""; dqf = 0   # dqf: any quoting seen, so the body joins nothing
            while (k <= n) {
                ch = substr(s, k, 1)
                if (ch ~ /[ \t<>|&;()]/) break
                if (ch ~ /[\\\047"]/ || (ch == "$" && substr(s, k + 1, 1) ~ /[\047"]/)) dqf = 1
                # A backslash that ends the line is a continuation: the delimiter goes on in the next
                # line (#1158), so it cannot be read from this one. Fail the whole input closed.
                if (ch == "\\" && k == n) { bad = 1; break }
                if (ch == "\\") { t = t substr(s, k + 1, 1); k += 2; continue }
                # $".." is a plain quoted word; $'..' is ANSI-C quoting (#1158). An escape in it
                # (\x41, \n, \101) is decoded by bash, and decoding is not done here: fail closed.
                if (ch == "$" && substr(s, k + 1, 1) == "\"") { k++; continue }
                if (ch == "$" && substr(s, k + 1, 1) == "\047") {
                    e = index(substr(s, k + 2), "\047")
                    if (!e || index(substr(s, k + 2, e - 1), "\\")) { bad = 1; break }
                    t = t substr(s, k + 2, e - 1); k += e + 2; continue
                }
                if (ch == "\047") {
                    e = index(substr(s, k + 1), ch)
                    if (!e) { bad = 1; break }
                    t = t substr(s, k + 1, e - 1); k += e + 1; continue
                }
                if (ch == "\"") {   # inside "..": \ before \ " $ ` drops the backslash, else literal
                    m = k + 1
                    while (m <= n && substr(s, m, 1) != "\"") {
                        cm = substr(s, m, 1); nx = substr(s, m + 1, 1)
                        if (cm == "\\" && (nx == "\\" || nx == "\"" || nx == "$" || nx == "`")) { t = t nx; m += 2 }
                        else { t = t cm; m++ }
                    }
                    if (m > n) { bad = 1; break }
                    k = m + 1; continue
                }
                t = t ch; k++
            }
            dlen = k - 1
            return t
        }
        { raw[NR] = $0 }
        # Body line of an UNQUOTED heredoc (#1168): bash joins `\<NL>` before comparing a line with
        # the delimiter, so `EO\` + `F` is the delimiter EOF. Join exactly the way the matcher does
        # for commands (an odd backslash run continues). A quoted delimiter joins nothing.
        pending {
            buf = buf $0
            if (!tq[ci] && buf ~ /(^|[^\\])(\\\\)*\\$/) { sub(/\\$/, "", buf); next }
            t = buf; buf = ""
            if (td[ci]) sub(/^\t+/, "", t)   # leading tabs go only for <<-, never for a plain <<
            if (t == tags[ci] && ++ci > nt) { pending = 0; nt = 0 }
            next
        }
        {
            n = length($0); i = 1
            bw = 1   # bw: the previous char was an unescaped, unquoted word boundary
            while (i <= n) {
                c = substr($0, i, 1); pb = bw; bw = 0
                if (q == "\047") { if (c == "\047") q = ""; i++; continue }
                if (q == "A") {
                    if (c == "\\") i++
                    else if (c == "\047") q = ""
                    i++; continue
                }
                if (q != "") {
                    if (c == "\\") i++
                    else if (c == q) q = ""
                    else if (c == "$" && substr($0, i + 1, 1) == "(") { push(i); i++ }
                    i++; continue
                }
                if (c == "$" && substr($0, i + 1, 1) == "(") { push(i); i += 2; continue }
                # Bare ((..)) arithmetic command (#1152): its << is a shift. Skip to the matching ))
                # on this line; none found means the shape is unreadable, so fail closed.
                # ponytail: quote-blind paren count; a subshell spelled ((cmd) | x) is skipped too
                # (over-read only, its heredoc body stays visible).
                if (c == "(" && pb && substr($0, i + 1, 1) == "(") {
                    j = i + 2; dp = 2
                    while (j <= n && dp > 0) {
                        cj = substr($0, j, 1)
                        if (cj == "(") dp++; else if (cj == ")") dp--
                        j++
                    }
                    if (dp > 0) bad = 1
                    i = j; continue
                }
                if (depth > 0 && c == "(") pd++
                if (depth > 0 && c == ")") { pd--; if (pd == 0) pop(); i++; continue }
                if (c ~ /[ \t;&|(]/) bw = 1
                if (c == "\\") { i += 2; continue }
                if (c == "\047" || c == "\"") { q = c; i++; continue }
                if (c == "$" && substr($0, i + 1, 1) ~ /[\047"]/) {
                    q = substr($0, i + 1, 1); if (q == "\047") q = "A"; i += 2; continue
                }
                if (c == "#" && pb) break
                if (c == "<" && ar) { i++; continue }
                if (c == "<" && substr($0, i, 3) == "<<<") { i += 3; continue }
                if (c == "<" && substr($0, i, 2) == "<<") {
                    rest = substr($0, i + 2); match(rest, /^-?[ \t]*/); plen = RLENGTH
                    tg = delim(substr(rest, plen + 1))
                    if (tg != "") { tags[++nt] = tg; tq[nt] = dqf; td[nt] = (substr(rest, 1, 1) == "-") }
                    i += 2 + plen + dlen   # several heredocs may share one line (#1152)
                    continue
                }
                i++
            }
        }
        # An odd run of backslashes ends an opener line (#1158): bash joins the next line to it, so the
        # body does not start where this scan thinks. Cannot be read here: fail the input closed.
        { out[++m] = $0; if (nt > 0) { pending = 1; ci = 1; if ($0 ~ /(^|[^\\])(\\\\)*\\$/) bad = 1 } }
        END { if (q != "" || depth > 0 || bad || pending) for (k = 1; k <= NR; k++) print raw[k]; else for (k = 1; k <= m; k++) print out[k] }
    ' "${1:--}"
}

# _expand_cd
# commit_expand_script's `cd`: move the tracked directory the way the shell will. A lone literal
# path replaces it (absolute) or is appended to it (relative); anything else (no argument, `cd -`,
# an option, an expansion, pushd/popd) makes it unknown until the next literal absolute `cd`.
_xphys_pwd() {
    local out
    # A trailing `x` keeps $(...) from eating a newline that ends the directory name; no x = a cd failed.
    out="$({ local d; for d in "$@"; do CDPATH='' cd -P -- "$d" 2>/dev/null || exit 1; done; pwd -P; printf x; })"
    _XPHYS_DIR="${out%$'\n'x}"
    [[ "$out" == *x ]]
}

_expand_cd() {
    local target="${_CMD_WORDS[1]:-}" was_cd="$_XDIR_CD"
    _XDIR_CD=1
    # `set -P` may or may not have run (_XPHYS 2): where a cd lands is unknown.
    if ((_XPHYS == 2)); then _XDIR_OK=0; return 0; fi
    # a link the command retargeted may change where a physical cd lands; a second cd while a failed
    # `cd &&` is still pending runs only if the first one worked: both worlds, so unknown
    if ((_XPHYS && _XLINKED || _XPEND)); then _XDIR_OK=0 _XPEND=0; return 0; fi
    if ((_XFORK)) && [[ "$target" != /* ]]; then _XDIR_OK=0; return 0; fi
    [[ "$target" == /* ]] && _XFORK=0
    case "$target" in
        '' | -* | '~'* | *'$'* | *'`'* | *'*'* | *'?'* | *'['* | *'{'* | *'\'*) _XDIR_OK=0; return 0 ;;
    esac
    local dest
    if [[ "${_CMD_WORDS[0]}" != cd || ${#_CMD_WORDS[@]} -ne 2 ]]; then
        _XDIR_OK=0
        return 0
    elif [[ "$target" == /* ]]; then
        dest="$target"
        if ((_XPHYS)); then
            _xphys_pwd "$target" && dest="$_XPHYS_DIR" || dest=''
            if [[ -z "$dest" ]]; then
                # Not resolvable now, and bash will resolve it physically later: lexical is no answer.
                [[ "/$target/" == *'/../'* ]] && { _XDIR_OK=0 _XPEND=0; return 0; }
                dest="$target"
            fi
        fi
    elif ((_XDIR_OK)); then
        if [[ "$_XDIR" == /* ]]; then
            _ccw_fold "$_XDIR/$target"   # bash's default cd -L folds `..` lexically, never through a link
            dest="$_CCW_FOLDED"
            # After `set -P` the shell follows the physical parent of a linked directory instead.
            if ((_XPHYS)); then
                _xphys_pwd "$_XDIR" "$target" && _CCW_FOLDED="$_XPHYS_DIR" || _CCW_FOLDED=''
                if [[ -n "$_CCW_FOLDED" ]]; then dest="$_CCW_FOLDED"
                elif [[ "/$target/" == *'/../'* ]]; then _XDIR_OK=0 _XPEND=0; return 0; fi
            fi
        else
            _XDIR="${_XDIR:+$_XDIR/}$target"
            [[ "/$target/" == *'/./'* || "/$target/" == *'/../'* ]] && _XDIR_OK=0
            return 0
        fi
    else
        return 0
    fi
    # A cd to something that is no directory fails at run time. After `&&` nothing more runs in that
    # chain (or the directory is made first: `mkdir r && cd r`), so the move stands until the chain
    # ends (_expand_end_chain); after `;`, a newline or `||` the shell stays where it was, and so
    # does the tracker.
    if [[ ! -d "$dest" ]]; then
        if ((!(_CMD_END & 128))); then _XDIR_CD="$was_cd"; return 0; fi
        if ((!_XPEND)); then _XPEND_DIR="$_XDIR" _XPEND_OK="$_XDIR_OK" _XPEND_CD="$was_cd" _XPEND=1; fi
        _XPEND_DEST="$dest"
    fi
    _XDIR="$dest" _XDIR_OK=1
    if ((_XCASEBAD)); then _XDIR_OK=0; fi
}

# _expand_end_chain
# A move provisional on a failed `cd .. &&` (see _expand_cd) is undone once the command before this
# one did not end in `&&` or a pipe: that chain is over, and the shell is back where it started,
# unless the tracker was moved on since by something that is not a failed cd.
_expand_end_chain() {
    ((_XPEND)) || return 0
    ((_CMD_PREV & 160)) && return 0
    # The restore assumes the cd failed; `mkdir r && cd r` made it succeed. Both worlds are possible, so
    # a relative cd from here on (_XFORK) leaves the directory unknown instead of picking one.
    [[ "$_XDIR" == "$_XPEND_DEST" ]] && { _XDIR="$_XPEND_DIR" _XDIR_OK="$_XPEND_OK" _XDIR_CD="$_XPEND_CD" _XFORK=1; }
    _XPEND=0
}

# _expand_dir_unknown
# This command may move the shell somewhere the tracker cannot follow (an `eval`, a function that
# runs `cd`): the directory is unknown, with the same exemptions as a plain cd (a pipe's left side,
# a background job and a pipe's right side move nothing, unless `shopt -s lastpipe`).
_expand_dir_unknown() {
    if ((_CMD_END & 96)); then return 0; fi
    if ((_CMD_PREV & 32)); then ((_XLASTPIPE)) && { _XDIR_OK=0 _XDIR_CD=1; }; return 0; fi
    _XDIR_OK=0 _XDIR_CD=1
}

# _expand_wrapped_cd
# `builtin cd` and `command [-p] cd` move the shell like a plain cd, but the tracker only reads a
# literal first word: succeed when the command is one of them, so the caller makes the directory unknown.
_expand_wrapped_cd() {
    local i=1
    [[ "${_CMD_WORDS[0]:-}" == builtin || "${_CMD_WORDS[0]:-}" == command ]] || return 1
    while [[ "${_CMD_WORDS[i]:-}" == -p || "${_CMD_WORDS[i]:-}" == -- ]]; do i=$((i + 1)); done
    [[ "${_CMD_WORDS[i]:-}" == cd || "${_CMD_WORDS[i]:-}" == pushd || "${_CMD_WORDS[i]:-}" == popd ]]
}

# _expand_strip_prefix
# Drop the words in front of the real command word of _CMD_WORDS: reserved words (`if`, `then`, `{`,
# `!` ...), `VAR=x` assignments and the prefix commands that run another command (`command`,
# `builtin`, `env [opts]`, `time`, `exec`, `nohup`, `timeout [opts] N`, `sudo [opts]`, `eval set`),
# so the script / `set -P` / cd checks see the word that really runs (#1202). A prefix is only
# skipped to find that word, never refused. _XSTRIP: 1 when a dropped word may keep the next one from
# running in this shell (then, command, env, sudo ...), else 0.
_expand_strip_prefix() {
    local -a w=("${_CMD_WORDS[@]}")
    local i=0 n=${#w[@]} a j c k split
    _XSTRIP=0 _XPFX=0 _XCOND=0 _XWORDS_TEXT="${_CMD_WORDS[*]}"
    while ((i < n)); do
        a="${w[i]}"
        j=$((i + 1))
        case "$a" in
            then | else | elif | do) _XCOND=1 ;;   # the branch may not run: a `set -P` behind it is unknown
            if | while | until | '{' | '!') ;;
            # `b=$(cmd` is a substitution, not a prefix, and `a-b=c` is no assignment: bash runs it as the command
            [A-Za-z_]*=*) [[ "$a" =~ ^[A-Za-z_][A-Za-z0-9_]*\+?= ]] || break; [[ "$a" == *['`(']* ]] && break ;;
            nohup) ;;
            rtk) [[ "${w[j]:-}" == proxy || "${w[j]:-}" == bypass ]] && j=$((j + 1)) ;;   # `rtk [proxy] ./bin/g?t` runs the glob's match (#1327)
            command | builtin)
                while [[ "${w[j]:-}" == -p || "${w[j]:-}" == -- ]]; do j=$((j + 1)); done
                [[ "${w[j]:-}" == -v || "${w[j]:-}" == -V ]] && break ;;
            time) while [[ "${w[j]:-}" == -p || "${w[j]:-}" == -- ]]; do j=$((j + 1)); done ;;
            exec)
                while [[ "${w[j]:-}" == -* ]]; do
                    [[ "${w[j]}" == -a ]] && j=$((j + 1))
                    [[ "${w[j]:-}" == -- ]] && { j=$((j + 1)); break; }
                    j=$((j + 1))
                done ;;
            eval) [[ "${w[j]:-}" == set ]] || break ;;
            env)
                while [[ "${w[j]:-}" == -* || "${w[j]:-}" == [A-Za-z_]*=* ]]; do
                    c="${w[j]}"
                    j=$((j + 1))
                    case "$c" in
                        -- ) ;;
                        -C | --chdir) _XCHDIR=1; j=$((j + 1)) ;;
                        -C* | --chdir=*) _XCHDIR=1 ;;
                        -u | --unset) j=$((j + 1)) ;;
                        -S | --split-string)
                            read -r -a split <<< "${w[j]:-}"
                            w=("${w[@]:0:j}" ${split[@]+"${split[@]}"} "${w[@]:j+1}")
                            n=${#w[@]} ;;
                    esac
                done ;;
            timeout)
                while [[ "${w[j]:-}" == -* ]]; do
                    [[ "${w[j]}" == -s || "${w[j]}" == -k || "${w[j]}" == --signal || "${w[j]}" == --kill-after ]] && j=$((j + 1))
                    j=$((j + 1))
                done
                j=$((j + 1)) ;;   # the duration
            sudo)
                while [[ "${w[j]:-}" == -* ]]; do
                    c="${w[j]}"
                    j=$((j + 1))
                    [[ "$c" == -- ]] && break
                    [[ "$c" == --chdir* || ( "$c" == -[!-]* && "$c" == *D* ) ]] && _XCHDIR=1
                    if [[ "$c" == --* ]]; then
                        [[ "$c" != *=* && "$c" =~ ^--(user|group|host|prompt|role|type|other-user|close-from|chdir|chroot|command-timeout)$ ]] && j=$((j + 1))
                        continue
                    fi
                    for ((k = 1; k < ${#c}; k++)); do
                        [[ "${c:k:1}" == [ughprtUCDT] ]] || continue
                        ((k == ${#c} - 1)) && j=$((j + 1))   # attached value (`-uroot`) takes no next word
                        break
                    done
                done ;;
            *) break ;;
        esac
        i=$j
        # these always run the next word in this shell (`{ cd d; }`, `! cd d`, `X=1 cd d`): nothing unknown
        case "$a" in if | while | until | '{' | '!' | time | [A-Za-z_]*=*) ;; *) _XSTRIP=1 ;; esac
        # only a keyword (not a command or assignment prefix) leaves the next `case` a reserved word
        case "$a" in then | else | elif | do | if | while | until | '{' | '!') ;; *) _XPFX=1 ;; esac
    done
    if ((_XCHDIR)); then _XDIR_OK=0; fi   # `env -C DIR` / `sudo -D DIR` run the command elsewhere: unknown
    ((i > n)) && i=$n
    _XNDROP=$i   # _CMD_QLEAD is not shifted: the word now first sits at _CMD_QLEAD[_XNDROP]
    _CMD_WORDS=(${w[@]+"${w[@]:i}"})
}

# _expand_redefined_cd
# A function named like a directory builtin replaces it: every later cd is the function, unknown.
_expand_redefined_cd() {
    case "$_XDEFN" in cd | pushd | popd) _XCDFUNCS+="$_XDEFN " ;; esac
}

# _expand_def_started
# A definition that starts while a body's saved directory is held (a nested definition, or a subshell
# body that never reached its `}`) cannot say where the restore belongs: drop the save and leave the
# directory unknown, so nothing is restored afterwards.
_expand_def_started() {
    [[ -n "$_XDEFSV" ]] && { _XDEFSV='' _XDIR_OK=0 _XDIR_CD=1; }
    return 0
}

# _expand_function_cd
# Track the functions whose body runs `cd`: the definition opens `name()` (a word that ends at the
# `)`) or `function name`, and its body runs up to a command that starts with `}`. A cd inside the
# body moves nothing now, so it is not applied; calling the function later makes the directory unknown.
_expand_function_cd() {
    local w first="${_CMD_WORDS[0]:-}"
    # the first command after a definition opens must start the brace body: any other body (a subshell,
    # `if`, ...) ends the definition at once and is read as ordinary commands (#1339)
    if ((_XDEFNEW)) && [[ -n "$first" ]]; then
        _XDEFNEW=0
        [[ "$first" == '{' ]] || { _XDEFN='' _XDEFD=0; }
    fi
    if [[ "$first" == function && -n "${_CMD_WORDS[1]:-}" ]]; then
        _expand_def_started
        _XDEFN="${_CMD_WORDS[1]%%(*}" _XDEFD=0
        [[ " ${_CMD_WORDS[*]} " == *' { '* ]] || _XDEFNEW=1
    elif [[ "$_CMD_END" == 16 ]] && { [[ "$first" == [A-Za-z_]*'(' && ${#_CMD_WORDS[@]} -eq 1 ]] \
        || [[ "$first" == [A-Za-z_]* && " if while until elif then else do time coproc " != *" $first "* \
            && "${_CMD_WORDS[1]:-}" == '(' && ${#_CMD_WORDS[@]} -eq 2 ]]; }; then
        _expand_def_started
        _XDEFN="${first%(}" _XDEFD=0 _XDEFNEW=1
        _expand_redefined_cd
        return 0
    elif [[ -z "$_XDEFN" ]]; then
        [[ -n "$first" && " $_XCDFUNCS" == *" $first "* ]] && return 1
        return 0
    elif [[ "$first" == '(' ]]; then
        _XDEFN=''
        return 0
    elif [[ "$first" == '}' ]]; then
        # a nested `{ ..; }` group closes before the function body does
        _XDEFD=$((_XDEFD - 1))
        if ((_XDEFD <= 0)); then
            _XDEFN=''
            [[ -n "$_XDEFSV" ]] && { _XDIR_OK="${_XDEFSV%:*}" _XDIR_CD="${_XDEFSV#*:}" _XDEFSV=''; }
        fi
        return 0
    fi
    _expand_redefined_cd
    for w in "${_CMD_WORDS[@]}"; do
        [[ "$w" == '{' ]] && _XDEFD=$((_XDEFD + 1))
        if [[ "$w" == cd || "$w" == pushd || "$w" == popd ]]; then
            _XCDFUNCS+="$_XDEFN "
            [[ -z "$_XDEFSV" ]] && _XDEFSV="$_XDIR_OK:$_XDIR_CD"   # a brace body moves only when called: unknown until it closes
            _XDIR_OK=0 _XDIR_CD=1
            return 2
        fi
    done
    return 0
}

# _expand_note_leftovers
# Routes that change the PATH lookup or the cd builtin without a `PATH=` word (#1339): a `for`, `read`,
# `printf -v`, `unset` or `declare` naming PATH, a `shopt` flag cluster with u or s on sourcepath, and
# `enable` naming cd. Same marks as the cases above: the PATH lookup or the directory is unknown.
_expand_note_leftovers() {
    local w prev='' cmd=''
    for w in "${_CMD_WORDS[@]}"; do
        case "$w" in
            for | read | unset | declare | typeset | local | printf | shopt | enable)
                # the first keyword is the command; a later one is only an operand of it
                if [[ -z "$cmd" ]]; then cmd="$w" prev="$w"; continue; fi ;;
        esac
        case "$cmd" in
            for) [[ "$prev" == for && "$w" == PATH ]] && _XPATHBAD=1 ;;
            read | unset) [[ "$w" == PATH ]] && _XPATHBAD=1 ;;
            declare | typeset | local) [[ "$w" == PATH || "$w" == *=PATH ]] && _XPATHBAD=1 ;;
            printf) [[ "$w" == -vPATH || "$prev" == -v && "$w" == PATH ]] && _XPATHBAD=1 ;;
            shopt) [[ "$w" == -*[us]* && " ${_CMD_WORDS[*]} " == *' sourcepath '* && ${#w} -gt 2 ]] && { _XPATHBAD=1 _XSRCPATH=1; } ;;
            enable) [[ "$w" == cd || "$w" == pushd || "$w" == popd ]] && _XCDFUNCS+="$w " ;;
        esac
        prev="$w"
    done
}

# _expand_substitution
# After a `cd`, a `$(..)` or backtick body of the current simple command runs in the directory the
# cd left, which the caller scanning that body on its own cannot know: expand it here, with the
# tracked directory, and keep only what it appended.
_expand_substitution() {
    local text="${_XWORDS_TEXT-${_CMD_WORDS[*]}}" body inner appended c start=0 depth=0 bt=0 i
    local -a bodies=()
    for ((i = 0; i < ${#text}; i++)); do
        c="${text:i:1}"
        if ((depth)); then
            [[ "$c" == '(' ]] && depth=$((depth + 1))
            if [[ "$c" == ')' ]]; then
                depth=$((depth - 1))
                ((depth)) || bodies+=("${text:start:i-start}")
            fi
        elif ((bt)); then
            if [[ "$c" == '`' ]]; then bodies+=("${text:start:i-start}"); bt=0; fi
        elif [[ "$c" == '`' ]]; then
            bt=1 start=$((i + 1))
        elif [[ "$c" == '$' && "${text:i+1:1}" == '(' ]]; then
            depth=1 start=$((i + 2)) i=$((i + 1))
        fi
    done
    ((depth || bt)) && bodies+=("${text:start}")   # never closed: read the rest, not less
    for body in ${bodies[@]+"${bodies[@]}"}; do
        # the trailing `x` keeps the newlines `$(...)` would strip, so the suffix length is exact
        inner="$(_CCM_BYTES="$_XBYTES" commit_expand_script "$body" "$_XDIR" "$_XDIR_OK" 1 "$_XPHYS" "$_XCDFUNCS"; printf x)"
        inner="${inner%x}"
        appended="${inner#"$body"}"
        _EXPANDED+="$appended"
        _XBYTES=$((_XBYTES + $(printf %s "$appended" | wc -c)))   # only the script text the nested call appended
    done
}

# commit_block_unresolved_script: refuse (exit 2) a command whose text commit_expand_script ended in
# a \036 byte, i.e. a script it could not read: a commit inside it would go unchecked (#1198).
commit_block_unresolved_script() {
    [[ "$1" == *$'\036'* ]] || return 0
    {
        echo "BLOCKED: this command runs a script the guard cannot read (its path depends on a"
        echo "directory the guard cannot determine, or the file is unreadable, over 256 KiB, or a"
        echo "missing source/.sh file), so it cannot rule out a commit inside it that breaks a rule."
        echo
        echo "Run the script by an absolute path, or run its commands directly. Bypassing a gate is"
        echo "OWNER-ONLY: the owner runs it with the '!' prefix, which skips this hook:"
        echo
        echo "  ! <command>"
    } >&2
    exit 2
}

# _expand_sourcepath NAME
# Find the file bash's `source NAME` reads for a name with no slash: the first $PATH entry holding a
# readable regular file of that name (an empty entry is the current directory, a relative one is
# relative to the tracked directory). Sets _XSRCFILE and succeeds, or fails when no entry has it.
_expand_sourcepath() {
    local dir entry
    local -a entries
    if ((_XPATHBAD)); then _expand_unresolved; return 1; fi
    IFS=: read -r -a entries <<< "${PATH:-}"
    for entry in ${entries[@]+"${entries[@]}"}; do
        dir="$entry"
        [[ -z "$dir" ]] && dir="$_XDIR"
        [[ "$dir" == /* ]] || dir="${_XDIR:+$_XDIR/}$dir"
        # a FIFO or device is read by bash but skipped by -f: unresolved
        if [[ -e "$dir/$1" && ! -f "$dir/$1" && ! -d "$dir/$1" ]]; then _expand_unresolved; return 1; fi
        if [[ -f "$dir/$1" && -r "$dir/$1" ]]; then _XSRCFILE="$dir/$1"; return 0; fi
    done
    return 1
}

# _expand_shebang_is_bash LINE
# True when the interpreter a `#!` line names is bash itself (`/bin/bash`, `/usr/bin/env bash`, also
# `env -S bash`), not a path or an argument that merely contains the letters.
_expand_shebang_is_bash() {
    local -a words
    read -r -a words <<< "${1#\#!}"
    local w
    for w in ${words[@]+"${words[@]}"}; do
        [[ "${w##*/}" == env || "$w" == -* ]] && continue
        [[ "$w" == bash || "$w" == /bin/bash || "$w" == /usr/bin/bash || "$w" == /usr/local/bin/bash ]]
        return
    done
    return 1
}

# _expand_alt_cd WAS_DIR WAS_OK TARGET
# Keep the alternate directory after a cd. A cd that may not have run (behind `&&`/`||`) or that an
# `||` follows (the right side runs where it failed) leaves the directory before it a candidate too.
# A second one while an alternate is open would need a list of candidates: the directory is unknown
# instead. An unconditional absolute cd settles the alternate; a relative one moves it along.
_expand_alt_cd() {
    local was_dir="$1" was_ok="$2" target="$3" cond=0
    if ((!_XDIR_OK)); then _XALT_OK=0; return 0; fi
    ((_CMD_PREV & 384 || _CMD_END & 256)) && cond=1
    # inside an `a && cd d && cd e` chain the second cd runs only where the first one landed
    ((_XALT_OK && _XALT_CHAIN && (_CMD_PREV & 128) && !(_CMD_END & 256))) && cond=0
    if ((cond)); then
        [[ "$was_dir" != "$_XDIR" ]] || return 0
        ((was_ok)) || return 0
        if ((_XALT_OK)); then _XDIR_OK=0 _XALT_OK=0; return 0; fi
        _XALT_DIR="$was_dir" _XALT_OK=1 _XALT_CHAIN=0
        ((_CMD_PREV & 128 && _CMD_END & 128)) && _XALT_CHAIN=1
        return 0
    fi
    ((_XALT_OK)) || return 0
    if [[ "$target" == /* ]]; then _XALT_OK=0; return 0; fi
    if ((_XPHYS)); then _XDIR_OK=0 _XALT_OK=0; return 0; fi
    if [[ "$_XALT_DIR" == /* ]]; then
        _ccw_fold "$_XALT_DIR/$target"
        _XALT_DIR="$_CCW_FOLDED"
    else
        _XALT_DIR="${_XALT_DIR:+$_XALT_DIR/}$target"
        [[ "/$target/" == *'/./'* || "/$target/" == *'/../'* ]] && { _XDIR_OK=0 _XALT_OK=0; }
    fi
    return 0
}

# _expand_frames_open N / _expand_frames_close
# N is how many `(` the current command opened: each saves the directory state. A command that ends at
# `)` restores the innermost one (an empty stack, a `name()` definition or a case pattern pops nothing
# it opened; a case pattern that does pop makes the directory unknown).
_expand_frames_open() {
    local k _US=$'\x1f'
    for ((k = 0; k < $1; k++)); do
        _XFR_DIR+=("$_XDIR") _XFR_OK+=("$_XDIR_OK") _XFR_CD+=("$_XDIR_CD") _XFR_ALT+=("$_XALT_DIR")
        _XFR_ALTOK+=("$_XALT_OK") _XFR_CHAIN+=("$_XALT_CHAIN") _XFR_PHYS+=("$_XPHYS") _XFR_FORK+=("$_XFORK")
        _XFR_PIPE+=("$_XLASTPIPE") _XFR_SRC+=("$_XSRCPATH")
        _XFR_PEND+=("$_XPEND$_US$_XPEND_OK$_US$_XPEND_CD$_US$_XPEND_DIR$_US$_XPEND_DEST")
    done
}

_expand_frames_close() {
    local n=${#_XFR_DIR[@]} first="${_CMD_WORDS[0]:-}" _US=$'\x1f'
    ((_CMD_END & 16)) || return 0
    ((_XCASEBAD)) && _XDIR_OK=0
    [[ "$first" == [A-Za-z_]*'(' && ${#_CMD_WORDS[@]} -eq 1 ]] && return 0
    ((n)) || return 0
    # a `)` ending a case pattern at the frame depth the case started in closes nothing
    ((${#_XCASE[@]} && n == _XCASE[${#_XCASE[@]} - 1])) && return 0
    # the case stack is ahead of the frames: the `)` pairing is lost, the directory is unknown
    ((${#_XCASE[@]} && n < _XCASE[${#_XCASE[@]} - 1])) && { _XDIR_OK=0; return 0; }
    n=$((n - 1))
    _XDIR="${_XFR_DIR[n]}" _XDIR_OK="${_XFR_OK[n]}" _XDIR_CD="${_XFR_CD[n]}" _XALT_DIR="${_XFR_ALT[n]}"
    _XALT_OK="${_XFR_ALTOK[n]}" _XALT_CHAIN="${_XFR_CHAIN[n]}" _XPHYS="${_XFR_PHYS[n]}" _XFORK="${_XFR_FORK[n]}"
    _XLASTPIPE="${_XFR_PIPE[n]}" _XSRCPATH="${_XFR_SRC[n]}"
    IFS="$_US" read -r _XPEND _XPEND_OK _XPEND_CD _XPEND_DIR _XPEND_DEST <<< "${_XFR_PEND[n]}"
    ((_XCASEBAD)) && _XDIR_OK=0
    unset "_XFR_DIR[n]" "_XFR_OK[n]" "_XFR_CD[n]" "_XFR_ALT[n]" "_XFR_ALTOK[n]" "_XFR_CHAIN[n]" "_XFR_PHYS[n]" "_XFR_FORK[n]" "_XFR_PIPE[n]" "_XFR_SRC[n]" "_XFR_PEND[n]"
    return 0
}

# commit_expand_script COMMAND [DIR [DIR_OK [CD_SEEN [PHYSICAL [CD_FUNCTIONS]]]]]
# Echo COMMAND; when a simple command of it runs a script, append that script's text so the caller
# can scan the commits inside. A script is `bash|sh [flags] <file>.sh`, `. <file>`, `source <file>`
# or a direct path (`./x.sh`, `sub/x`). A relative path resolves through the directory the command
# starts in (DIR, default the working directory; DIR_OK=0 says it is unknown) moved by every
# `cd` before it (a `CDPATH=` word, or a cd after a pipe once `shopt -s lastpipe` ran, makes it
# unknown; `eval cd`, `builtin cd`, `command cd` and a function whose body runs cd do the same; a
# move past a failed `cd .. &&` ends with its chain; `set -P` resolves `..` physically; a
# slash-less `.`/source name is read from $PATH first, as bash does, #1199).
# The bodies of a `$(..)` or backtick after a `cd` are expanded the same way, so
# that part recurses through nested bodies; a script file is read one level only, never its own
# scripts. A readable regular file of at most 256 KiB is appended.
# When a script path cannot be resolved (#1196) the text ends in a \036 separator byte instead,
# which the guards that must not miss a hidden commit already refuse (gate_bypass_guard treats it
# as a desync): a relative path whose directory is unknown, a file that exists but cannot be read
# or is over 256 KiB, and a file that does not exist after a `cd`, in the `.`/source shape, or as a
# direct `.sh`. Skipped (fail open, nothing appended): syntax-only runs (`-n`), a path built from
# expansion (`$x`, a backtick, `~`), a missing plain `bash x.sh` or direct non-`.sh` path with no
# `cd` before it (`make && ./build/app`), a file with a NUL in its first line (bash refuses it
# too), and a directory. Heredoc bodies are KEPT here (the title guard reads a `-F-` heredoc title
# from them); commit_inline_messages() drops them before parsing commands.
commit_expand_script() {
    _EXPANDED="$1"
    _XDIR="${2:-$PWD}" _XDIR_OK="${3:-1}" _XDIR_CD="${4:-0}" _XPHYS="${5:-0}" _XCDFUNCS="${6:- }"
    _XLASTPIPE=0 _XSRCPATH=1 _XPATHBAD=0 _XLINKED=0 _XDEFD=0 _XPEND=0 _XPEND_DEST='' _XPEND_DIR='' _XPEND_OK=1 _XPEND_CD=0 _XDEFN='' _XDEFSV='' _XDEFNEW=0 _XFORK=0
    _XALT_OK=0 _XALT_DIR='' _XALT_CHAIN=0 _XCASE=() _XCASEBAD=0 _XBYTES="$([[ "${_CCM_BYTES:-}" =~ ^[0-9]+$ ]] && echo "$_CCM_BYTES" || echo 0)" _XCAP=36864 _XALTDONE=0 _XGLOBHIT=0 _XGLOBOPT=0 _XFR_DIR=() _XFR_OK=() _XFR_CD=() _XFR_ALT=() _XFR_ALTOK=()
    _XFR_PEND=() _XFR_CHAIN=() _XFR_PHYS=() _XFR_FORK=() _XFR_PIPE=() _XFR_SRC=()
    _expand_unresolved() { _EXPANDED+=$'\n\036'; }
    # `ca''se`, `\case`, `es''ac`: the tokenizer drops the quotes, so whether the word is the keyword is
    # unreadable. Seen anywhere in the text, the directory stays unknown for the whole command.
    local _q="['\"\\$]" _qr   # `$''` and `$""` quote like `''`
    _qr="c${_q}+a${_q}*s${_q}*e|ca${_q}+s${_q}*e|cas${_q}+e|e${_q}+s${_q}*a${_q}*c|es${_q}+a${_q}*c|esa${_q}+c|${_q}+esac|${_q}+case|case(''|\"\"|\\\\|\\$'|\\$\")|esac(''|\"\"|\\\\|\\$'|\\$\")"
    [[ "$1" =~ $_qr ]] && { _XCASEBAD=1 _XDIR_OK=0; }
    # _glob_all DIR PATTERN: every name PATTERN may expand to in DIR, NUL-separated (at most 257: the
    # caller refuses above 256). The union of a case-insensitive and a case-sensitive pass, dotfiles
    # included: nocaseglob folds both ends of a range (`[A-z]` loses `_`), so neither pass alone is a
    # superset, and order, GLOBIGNORE, locale and inherited glob options cannot hide a file (#1296).
    _glob_all() {
        (CDPATH='' cd -- "$1" 2>/dev/null || exit 0
            unset GLOBIGNORE; shopt -u failglob; shopt -s nullglob nocaseglob dotglob; IFS=''
            local pat="$2"
            # shellcheck disable=SC2086 # the glob must expand
            set -- $pat
            local -A seen=()
            local -a all=("$@")
            shopt -u nocaseglob
            # shellcheck disable=SC2086
            set -- $pat
            all+=("$@")
            local f
            for f in "${all[@]}"; do
                [[ -n "${seen[$f]+x}" ]] && continue
                seen[$f]=1
                printf '%s\0' "$f"
            done | head -z -n 257)
    }
    # _glob_hits DIR PATTERN: fill _XHITS from _glob_all; status 1 above the cap (unresolved).
    _glob_hits() {
        _XHITS=()
        mapfile -d '' -t _XHITS < <(_glob_all "$1" "$2")
        ((${#_XHITS[@]} <= 256)) || { _XHITS=(); return 1; }
    }
    # _expand_glob FILE [MODE]: set _XGLOBS to every file the glob FILE names in the tracked directory,
    # as `bash *.sh` may run it; FILE alone when it has no glob character or matches nothing, or when
    # MODE is a literal one (the word may have been quoted: the tokenizer has dropped the quotes).
    _expand_glob() {
        _XGLOBS=("$1") _XPAT="$1" _XALTDONE=0 _XGLOBHIT=0
        if [[ "${2:-0}" != 0 ]]; then _XPAT=''; return 0; fi
        [[ "$1" == *[*?[]* ]] || return 0
        # nocaseglob changes what a negated class matches: not modelled, so unresolved
        if [[ "$1" == *'[!'* || "$1" == *'[^'* ]]; then _expand_unresolved; return 0; fi
        # a glob option set by the command itself is not modelled: the match is unknown
        if ((_XGLOBOPT)); then _expand_unresolved; return 0; fi
        if [[ "$1" == /* ]]; then
            _glob_hits . "$1" || { _expand_unresolved; return 0; }
        elif ((_XDIR_OK)); then
            _glob_hits "${_XDIR:-.}" "$1" || { _expand_unresolved; return 0; }
        else
            return 0
        fi
        ((${#_XHITS[@]})) && { _XGLOBS=("${_XHITS[@]}") _XGLOBHIT=1; }
        return 0
    }
    # _expand_interp_glob WORD: a glob command word that can name bash or sh. One match is that
    # interpreter (sets first); none or several are unresolved. A word that cannot name one is skipped.
    _expand_interp_glob() {
        local b="${1##*/}" dir=.
        # a glob option the command set itself is not modelled: the match is unknown
        if ((_XGLOBOPT)); then _expand_unresolved; return 0; fi
        # a bracket expression (`[!B]`, `[Z-b]`) can match what the lowercase pre-filter below drops
        if [[ "$b" == *'['*']'* ]]; then _expand_unresolved; return 0; fi
        b="${b,,}"   # an inherited nocaseglob can match the name in another case
        # a name that cannot be bash or sh may still be git or a wrapper (#1327): refused below when it matches
        local shellish=0
        # shellcheck disable=SC2053 # the word is the pattern, on purpose
        [[ bash == $b || sh == $b ]] && shellish=1
        if [[ "$1" != /* ]]; then
            # a cd that may not have run leaves a second directory to resolve in: unresolved
            ((_XDIR_OK && !_XALT_OK)) || { _expand_unresolved; return 0; }
            dir="${_XDIR:-.}"
        fi
        _glob_hits "$dir" "$1" || { _expand_unresolved; return 0; }
        # no match: bash keeps the word literal and runs nothing (a heredoc line or case pattern too)
        if ((!shellish)); then
            # a match runs only when it is executable: a data file (`*.txt` in a case or heredoc) cannot
            local h
            for h in ${_XHITS[@]+"${_XHITS[@]}"}; do
                [[ "$h" == /* ]] || h="$dir/$h"
                [[ -f "$h" && -x "$h" ]] && { _expand_unresolved; break; }
            done
            return 0
        fi
        if ((${#_XHITS[@]} == 1)) && [[ "${_XHITS[0]##*/}" == bash || "${_XHITS[0]##*/}" == sh ]]; then
            first="${_XHITS[0]}"
        else
            _expand_unresolved
        fi
    }
    # _brace_first WORD: print the first word bash's brace expansion makes of WORD (`a.{sh,x}` ->
    # `a.sh`) without evaluating anything. Status 0 printed it, 1 WORD has no brace expression (a lone
    # `{x}` or `${x}` stays literal), 2 it cannot be resolved safely (a `..` sequence, a nested or
    # stacked group, a character outside plain names): the caller treats that as unreadable.
    _brace_first() {
        local w="$1" pre rest body post alt safe='^[]A-Za-z0-9_./+*?[-]*$'
        [[ "$w" == *'{'*'}'* && "$w" != *'${'* ]] || return 1
        pre="${w%%\{*}" rest="${w#*\{}"
        body="${rest%%\}*}" post="${rest#*\}}"
        [[ "$body" == *'{'* ]] && return 2
        [[ "$body" == *,* || "$body" == *..* ]] || { [[ "$post" == *'{'* ]] && return 2; return 1; }
        [[ "$body" == *..* || "$post" == *[{}]* ]] && return 2
        alt="${body%%,*}"
        [[ "$pre" =~ $safe && "${body//,/}" =~ $safe && "$post" =~ $safe ]] || return 2
        printf '%s' "$pre$alt$post"
    }
    # _expand_candidates WORD [literal]: the names WORD may stand for, in _XCANDS with a mode in _XCNG
    # (0 expand as a glob, 1 a plain name, 2 the word read literally, kept only where that file exists):
    # the word as written, its brace expansion, and, because a quoted or escaped glob or brace is a
    # plain name, the glob and brace characters taken literally.
    _expand_candidates() {
        local b rc=0
        _XCANDS=("$1") _XCNG=(0)
        [[ "${2:-}" == literal ]] && { _XCNG=(1); return 0; }
        [[ "$1" == *[*?[]* || "$1" == *'{'* ]] && { _XCANDS+=("$1"); _XCNG+=(2); }
        b="$(_brace_first "$1")" || rc=$?
        ((rc == 2)) && { _expand_unresolved; return 0; }
        ((rc)) && return 0
        # a brace word that makes an option (or nothing) is several argv words: the script is elsewhere
        [[ -z "$b" || "$b" == -* ]] && { _expand_unresolved; return 0; }
        [[ "$b" != "$1" ]] || return 0
        _XCANDS+=("$b") _XCNG+=(0)
        [[ "$b" == *[*?[]* ]] && { _XCANDS+=("$b"); _XCNG+=(2); }
        return 0
    }
    # _expand_alt_append FILE PATH: a cd that may not have run leaves the directory before it a
    # candidate too, so a script of that name there is read as well; missing or unreadable there is
    # no finding. PATH is where the tracked directory already reads it from.
    _expand_alt_append() {
        local alt="${_XALT_DIR:+$_XALT_DIR/}$1" hit=''
        # inside `a && cd d && cmd` cmd runs only where the cd landed; the alternate is back once the list ends
        ((_XALT_CHAIN && (_CMD_PREV & 128))) && return 0
        # a glob names the file in the alternate directory by its own match, not the starting one's
        if ((_XALT_OK)) && [[ "$_XPAT" == *[*?[]* && "$_XPAT" != /* ]]; then
            ((_XALTDONE)) && return 0
            _XALTDONE=1
            _glob_hits "${_XALT_DIR:-.}" "$_XPAT" || { _expand_unresolved; return 0; }
            ((${#_XHITS[@]})) || _XHITS=("$_XPAT")
            for hit in "${_XHITS[@]}"; do _expand_alt_read "${_XALT_DIR:+$_XALT_DIR/}$hit" "$2" "$3" "$1"; done
            return 0
        fi
        _expand_alt_read "$alt" "$2" "$3" "$1"
    }
    # _expand_alt_read ALT PATH SHAPE NAME: read one alternate-directory script.
    _expand_alt_read() {
        local alt="$1"
        ((_XALT_OK)) && [[ "$alt" != "$2" && -f "$alt" && -r "$alt" ]] || return 0
        if (($(wc -c < "$alt") > 262144)); then
            # same limit as the main path: a big script is unreadable here, not clean (#1205, #1199)
            _expand_unresolved
            return 0
        fi
        _expand_budget "$alt" || return 0
        _EXPANDED+=$'\n'"$(cat "$alt" 2>/dev/null)"
    }
    # _expand_budget PATH: charge PATH to the text cap (36 KiB in total, carried into nested calls) and
    # refuse a line over 8 KiB. The guards scan the text in quadratic time (20 KB 8 s, 36 KB ~35 s, so
    # the worst case stays near 35 s): past either limit the script is unresolved.
    _expand_budget() {
        _XBYTES=$((_XBYTES + $(wc -c < "$1")))
        # the tokenizer reads the text without NULs and with backslash continuations joined: so does this
        if ((_XBYTES > _XCAP)) || ! tr -d '\0' < "$1" | sed -e ':a' -e '/\\$/{N;s/\\\n//;ba' -e '}' \
            | LC_ALL=C awk 'length > 8191 { exit 1 }'; then
            _expand_unresolved
            return 1
        fi
    }
    # _expand_procsub_file: for `bash <(cmd)` / `. <(cmd)` the script is cmd's output. Only the
    # single-file `<(cat FILE)` reads FILE (sets file, procsub); any other body is unresolved (#1198).
    _expand_procsub_file() {
        [[ "$file" == '<('* ]] || return 0
        local i nxt name
        for ((i = 1; i < ${#_CMD_WORDS[@]}; i++)); do [[ "${_CMD_WORDS[i]}" == "$file" ]] && break; done
        # the `)` closing the body ends the command's words, so FILE must be the last word
        nxt="${_CMD_WORDS[i + 1]:-}"
        name="$nxt"
        if [[ "$file" == '<(cat' && $((i + 2)) -eq ${#_CMD_WORDS[@]} && -n "$name" && "$name" != -* \
            && "$name" != *[\<\>\(\)\;\&\|\$\`\"\'\\*?[]* ]]; then
            file="$name" procsub=1
            return 0
        fi
        _expand_unresolved
        return 1
    }
    # _expand_one: a `(` opens a frame holding the directory state and the `)` that ends a command
    # restores it, so a cd inside a subshell is followed there and forgotten after it (#1205).
    _expand_one() {
        local rc=0

        _expand_end_chain
        _ccw_peel   # `(bash x.sh)`: the subshell opener is no part of the command word
        _expand_frames_open "$_CCW_PEELED"
        local -a orig=("${_CMD_WORDS[@]}")   # the body drops prefix words; the frame close reads them whole
        local sv_ok="$_XDIR_OK"
        _XCHDIR=0
        _expand_one_body || rc=$?
        ((_XCHDIR)) && _XDIR_OK="$sv_ok"   # the chdir option moved this command only, not the shell
        _CMD_WORDS=("${orig[@]}")
        _expand_frames_close
        return "$rc"
    }
    _expand_one_body() {
        local file='' w syntax_only=0 first shape='' interp=bash fn_rc=0 cmode=0 procsub=0 literal=''
        first="${_CMD_WORDS[0]:-}"
        [[ " ${_CMD_WORDS[*]} " == *GLOBIGNORE=* || " ${_CMD_WORDS[*]} " == *' LC_ALL='* ]] && _XGLOBOPT=1
        [[ " ${_CMD_WORDS[*]} " == *' LC_COLLATE='* || " ${_CMD_WORDS[*]} " == *' export GLOBIGNORE'* ]] && _XGLOBOPT=1
        _expand_function_cd || fn_rc=$?
        ((fn_rc == 2)) && return 0
        ((fn_rc == 1)) && _expand_dir_unknown
        for w in "${_CMD_WORDS[@]}"; do   # CDPATH changes where a relative cd goes: the directory is unknown
            [[ "$w" == CDPATH=* ]] && { _XDIR_OK=0 _XDIR_CD=1; }
        done
        # a PATH set here is where a slash-less source name is read from: not modelled, so unresolved
        for w in "${_CMD_WORDS[@]}"; do [[ "$w" == *PATH=* || "$w" == *PATH+=* ]] && _XPATHBAD=1; done
        _expand_note_leftovers
        _expand_strip_prefix
        first="${_CMD_WORDS[0]:-}"
        [[ "$first" == ln ]] && _XLINKED=1
        # only an unquoted `case WORD in` opens a case: a lone or quoted `case` is a plain command
        if [[ "$first" == case ]] && ((_XPFX)); then
            _XCASEBAD=1 _XDIR_OK=0 _XDIR_CD=1   # `command case`: no reserved word, nothing the guard reads
        elif [[ "$first" == case ]] && ((!(${_CMD_QLEAD[_XNDROP]:-0} & 1))); then
            # `case a in esac` closes itself: its esac is in these words, so nothing is left open
            ((!(${_CMD_QLEAD[_XNDROP + 3]:-0} & 11) && !(${_CMD_QLEAD[_XNDROP + 2]:-0} & 11))) && [[ "${_CMD_WORDS[2]:-}" == in \
                && "${_CMD_WORDS[3]:-}" == "esac" ]] || _XCASE+=("${#_XFR_DIR[@]}")
            # `in` not found right after the word (`case a\nin`, `case $(x) in`): the shape is not read
            [[ "${_CMD_WORDS[2]:-}" == in ]] || { _XCASEBAD=1 _XDIR_OK=0 _XDIR_CD=1; }
        fi
        [[ "$first" == "esac" ]] && ((${#_XCASE[@]})) && unset "_XCASE[${#_XCASE[@]}-1]"
        # a glob option is changed only by a `shopt` in command position (or one `eval` runs)
        [[ "$first" == shopt || "$first" == eval ]] && [[ " ${_CMD_WORDS[*]} " == *' shopt '* \
            && " ${_CMD_WORDS[*]} " == *[Gg]lob* ]] && _XGLOBOPT=1
        if ((_XSTRIP)) && [[ "$first" == cd || "$first" == pushd || "$first" == popd ]]; then
            _expand_dir_unknown   # behind a reserved or prefix word the move may not happen: unknown
            return 0
        fi
        [[ "$first" == shopt && " ${_CMD_WORDS[*]} " == *' lastpipe '* ]] && _XLASTPIPE=1
        [[ "$first" == shopt && " ${_CMD_WORDS[*]} " == *' sourcepath '* && " ${_CMD_WORDS[*]} " == *' -u '* ]] && _XSRCPATH=0
        [[ "$first" == shopt && " ${_CMD_WORDS[*]} " == *' sourcepath '* && " ${_CMD_WORDS[*]} " == *' -s '* ]] && _XSRCPATH=1
        # `set -P` and `set -o physical` make `cd ..` follow the physical parent of a linked directory.
        # Options end at `--`, a lone `-` or the first operand. A pipeline/background child never reaches
        # this shell; a set after `&&`/`||` (or a last pipe element under lastpipe) may not have run: 2.
        if [[ "$first" == set ]] && ! ((_CMD_END & 96)) && { ! ((_CMD_PREV & 32)) || ((_XLASTPIPE)); }; then
            local swarg='' newphys=$_XPHYS redir=0 sawp=0
            for w in "${_CMD_WORDS[@]:1}"; do
                [[ "$w" == *[\<\>]* ]] && redir=1
                if [[ "$swarg" == -o || "$swarg" == +o ]]; then
                    [[ "$w" == physical ]] && { sawp=1; [[ "$swarg" == -o ]] && newphys=1 || newphys=0; }
                    swarg=''
                    continue
                fi
                swarg=''
                case "$w" in
                    -o | +o) swarg="$w" ;;
                    -- | -) break ;;
                    --*) ;;
                    -[a-zA-Z]*) [[ "$w" == *P* ]] && { sawp=1; newphys=1; }; [[ "$w" == *o* ]] && swarg=-o ;;
                    +[a-zA-Z]*) [[ "$w" == *P* ]] && { sawp=1; newphys=0; }; [[ "$w" == *o* ]] && swarg=+o ;;
                    *[\<\>]*) ;;
                    *) ((redir)) || break ;;
                esac
            done
            # A redirection hides where the operands start: any mention of P stays unknown.
            ((redir)) && [[ " ${_CMD_WORDS[*]} " == *P* || " ${_CMD_WORDS[*]} " == *physical* ]] && newphys=2
            if ((sawp || newphys == 2)); then
                if (((_CMD_PREV & 384 || _XCOND) && newphys != _XPHYS)); then _XPHYS=2; else _XPHYS=$newphys; fi
            fi
        fi
        case "$first" in
            builtin | command) _expand_wrapped_cd && _expand_dir_unknown ;;
            # `eval` runs a string that may hold a cd: the directory is unknown from here on.
            eval)
                [[ " ${_CMD_WORDS[*]:1} " =~ [^[:alnum:]_./-](cd|pushd|popd)[^[:alnum:]_./-] ]] && _expand_dir_unknown ;;
            # A cd that ends at a pipe or `&`, or follows a pipe, runs in a child shell and moves nothing,
            # unless `shopt -s lastpipe` runs the last pipeline element here: then it is unknown.
            cd | pushd | popd)
                if ((_CMD_END & 96)); then return 0; fi
                if ((_CMD_PREV & 32)); then ((_XLASTPIPE)) && { _XDIR_OK=0 _XDIR_CD=1; }; return 0; fi
                [[ " $_XCDFUNCS" == *" $first "* ]] && return 0   # a function of that name: already unknown
                # inside a case the branch may not run: a cd there leaves the directory unknown
                if ((${#_XCASE[@]})); then _expand_dir_unknown; return 0; fi
                local was_dir="$_XDIR" was_ok="$_XDIR_OK"
                _expand_cd
                _expand_alt_cd "$was_dir" "$was_ok" "${_CMD_WORDS[1]:-}"
                return 0 ;;
        esac
        ((_XDIR_CD)) && _expand_substitution
        # a globbed interpreter path (`/bin/ba?h`) runs the first file it names
        local first0="$first"
        # a brace expression or glob in the command word of a script path is not modelled: refuse
        if [[ "$first" != '{' && ( "$first" == *'{'*[,.]*'}'* || "$first" == *.sh && "$first" == *[*?[]* ) ]]; then
            _expand_unresolved
            return 0
        fi
        [[ "$first" == *[*?[]* && "$first" != '[' && "$first" != '[[' ]] && _expand_interp_glob "$first"
        # an extglob command word (`@(g)it`) is the same unmodelled expansion (#1327)
        [[ "$first" =~ [@!+]\( ]] && { _expand_unresolved; return 0; }
        if [[ "${first##*/}" == "bash" || "${first##*/}" == "sh" ]]; then
            shape=shell interp="${first##*/}"
            for w in "${_CMD_WORDS[@]:1}"; do
                if [[ "$w" == -* ]]; then
                    [[ "$w" != --* && "$w" == *n* ]] && syntax_only=1
                    [[ "$w" != --* && "$w" == *c* ]] && cmode=1
                    continue
                fi
                file="$w"
                break
            done
            ((syntax_only)) && return 0
            _expand_procsub_file || return 0
        elif [[ "$first" == . || "$first" == source ]]; then
            shape=dot file="${_CMD_WORDS[1]:-}"
            _expand_procsub_file || return 0
        elif [[ "$first" == */* ]]; then
            shape=direct file="$first0"   # the word as written: its candidates add the glob and literal reads
        elif [[ "$first" == *.sh && "$first" != *[\$\`~]* ]] && ((_XDIR_OK)) && _expand_sourcepath "$first"; then
            # A bare `x.sh` runs the first $PATH match, never ./x.sh unless `.` is on PATH (#1198).
            shape=direct file="$_XSRCFILE" literal=literal
        else
            return 0
        fi
        # the word may be a glob, a brace expansion or a quoted glob: read every file it may stand for
        local -a cands cmodes
        local ci interp0="$interp" p
        # an extglob script name (`bash @(evil).sh`) is not expanded here: refuse it (#1327)
        if ((!cmode)) && [[ "$file" =~ [@?*+!]\( ]]; then _expand_unresolved; return 0; fi
        _expand_candidates "$file" "$literal"
        cands=("${_XCANDS[@]}") cmodes=("${_XCNG[@]}")
        for ((ci = 0; ci < ${#cands[@]}; ci++)); do
            interp="$interp0" file="${cands[ci]}"
            if ((cmodes[ci] == 2)); then   # the literal reading counts only where that file exists
                p="$file"
                [[ "$p" == /* ]] || { ((_XDIR_OK)) && p="${_XDIR:+$_XDIR/}$p" || continue; }
                [[ -e "$p" ]] || continue
            fi
            _expand_glob "$file" "${cmodes[ci]}"
            for file in "${_XGLOBS[@]}"; do
                if [[ "$shape" == shell ]] && ((!procsub)) && [[ "${file,,}" != *.sh ]]; then
                    # a glob that may name a `.sh` in a directory the guard cannot determine is unreadable
                    [[ "$_XPAT" == *[*?[]* && "$_XPAT" != /* ]] && ((!_XDIR_OK && !cmode)) && _expand_unresolved
                    [[ "$_XPAT" == *[*?[]* ]] && _expand_alt_append "$file" '' shell
                    continue
                fi
                _expand_read_script
            done
        done
        return 0
    }
    # _expand_read_script: append the script `file` names (shape, interp, procsub, cmode come from the
    # _expand_one_body that calls this, by dynamic scope); an unreadable one ends in the \036 separator.
    _expand_read_script() {
        local path strict nulfirst
        [[ -n "$file" ]] || return 0
        ((_XGLOBHIT)) || [[ "$file" != *'$'* && "$file" != *'`'* && "$file" != '~'* ]] || return 0
        path="$file"
        if [[ "$file" != /* ]]; then
            ((_XDIR_OK)) || { _expand_unresolved; return 0; }
            path="${_XDIR:+$_XDIR/}$file"
            # A slash-less `.` / source name is looked up in $PATH first (bash's sourcepath), and the
            # tracked directory only when no PATH entry has it: that PATH file is the one that runs.
            # a `<(cat FILE)` operand is cat's argument, a plain cwd path, never a sourcepath name
            if [[ "$shape" == dot && "$file" != */* ]] && ((_XSRCPATH && !procsub)); then
                _expand_sourcepath "$file" && path="$_XSRCFILE"
            fi
            _expand_alt_append "$file" "$path" "$shape"
        fi
        if [[ ! -e "$path" ]]; then
            # Missing is refused only where it can hide a script: after a cd, in the `.`/source shape,
            # or for a `.sh`. A plain `bash x.sh` and a build output (`make && ./build/app`) stay allowed.
            strict=1
            [[ "$shape" == shell ]] && strict=$_XDIR_CD
            # After a cd into a directory that does not exist yet (`mkdir r && cd r && bash i.sh`)
            # nothing can be read: the same generate-then-run limit as without a cd, not a decoy.
            [[ "$path" == */* && ! -d "${path%/*}" ]] && strict=0
            [[ "$shape" == direct && "$file" != *.sh ]] && strict=0
            ((strict)) && _expand_unresolved
            return 0
        fi
        [[ -f "$path" ]] || return 0
        [[ -r "$path" ]] || { _expand_unresolved; return 0; }
        # bash refuses a file only when a NUL sits in its first line (check_binary_file): a NUL later
        # on does not stop it, so only that case is skipped as a binary.
        # The skip holds only for bash: a `sh` (dash) or a non-bash shebang runs the file past the NUL.
        # 2>/dev/null: grep -q closes the pipe early and uutils head reports the broken pipe on stderr (#1341).
        if head -n 1 "$path" 2>/dev/null | head -c 80 2>/dev/null | LC_ALL=C grep -qaP '\x00'; then
            nulfirst="$(head -n 1 "$path" 2>/dev/null | head -c 80 2>/dev/null | tr -d '\0')"
            [[ "$shape" == direct && "$nulfirst" == '#!'* ]] && ! _expand_shebang_is_bash "$nulfirst" && interp='sh'
            [[ "$interp" == bash ]] && return 0
        fi
        if (($(wc -c < "$path") > 262144)); then
            # Over 256 KiB is unread, so unresolved: a binary was skipped above (NUL in its first line) (#1199).
            _expand_unresolved
            return 0
        fi
        _expand_budget "$path" || return 0
        _EXPANDED+=$'\n'"$(cat "$path" 2>/dev/null)"
    }
    _for_each_command "$1" _expand_one
    printf '%s' "$_EXPANDED"
}

# commit_source_dir COMMAND MODE
# MODE is `file` (a `-F <path>` commit) or `stdin` (a `-F -` commit). Sets COMMIT_SOURCE_DIR to the
# `git -C` directory of the commit that carries that flag, and COMMIT_SOURCE_FOUND=1; when no
# commit carries it (or the flag is spelled in a form this does not read) COMMIT_SOURCE_FOUND=0 and
# the caller must fail open: the link between the message source and its commit is uncertain.
commit_source_dir() {
    COMMIT_SOURCE_DIR=''
    COMMIT_SOURCE_FILE=''
    COMMIT_SOURCE_FOUND=0
    _SRC_MODE="$2"
    _SRC_SEEN=0
    _SRC_AMBIGUOUS=0
    _find_source() {
        local i w v
        ((_SRC_AMBIGUOUS)) && return 0
        _words_invoke_commit || return 0
        for ((i = _COMMIT_ARGS_FROM; i < ${#_CMD_WORDS[@]}; i++)); do
            w="${_CMD_WORDS[i]}"
            case "$w" in
                -F | --file) v="${_CMD_WORDS[i + 1]:-}" ;;
                --file=*) v="${w#--file=}" ;;
                -F?*) v="${w#-F}" ;;
                *) continue ;;
            esac
            if [[ ( "$_SRC_MODE" == stdin && "$v" == "-" ) || ( "$_SRC_MODE" == file && "$v" != "-" ) ]]; then
                # A second matching commit makes the association with the heredoc ambiguous: fail open.
                if ((_SRC_SEEN)); then COMMIT_SOURCE_FOUND=0; _SRC_AMBIGUOUS=1; return 0; fi
                _SRC_SEEN=1
                # A relative -F of a commit whose directory is unknown (GIT_DIR, an expansion in -C), or
                # ANY -F of a sudo chroot (its paths are the jail's), resolves somewhere we cannot name:
                # not found, so no hook touches the host's file (#1175). It still counts as seen above.
                if [[ "$_SRC_MODE" == file && "$COMMIT_COMMAND_GIT_DIR_UNRESOLVED" == 1 ]] \
                    && [[ "$v" != /* || "$COMMIT_COMMAND_GIT_DIR_REASON" == chroot ]]; then
                    COMMIT_SOURCE_FOUND=0
                    return 0
                fi
                # shellcheck disable=SC2034  # read by the hooks that source this file
                COMMIT_SOURCE_DIR="$COMMIT_COMMAND_GIT_DIR"
                # shellcheck disable=SC2034  # read by the hooks that source this file
                COMMIT_SOURCE_FILE="$v"
                # shellcheck disable=SC2034  # read by the hooks that source this file
                COMMIT_SOURCE_FOUND=1
                # shellcheck disable=SC2034  # read by the hooks that source this file
                COMMIT_SOURCE_HAS_M=0
                for v in "${_CMD_WORDS[@]:_COMMIT_ARGS_FROM}"; do
                    # shellcheck disable=SC2034  # read by the title guard
                    [[ "$v" == -m || "$v" == --message || "$v" == --message=* || "$v" == -m?* ]] && COMMIT_SOURCE_HAS_M=1
                done
                return 0
            fi
        done
    }
    _for_each_command "$(printf '%s' "$1" | _strip_heredoc_bodies)" _find_source
}

# _collect_commit_messages
# For the global `_CMD_WORDS`: when it is a `git commit` with inline messages, append one element to
# COMMIT_MESSAGE_SETS holding its -m / --message values joined by `_MSG_SEP`, and that commit's
# `git -C` directory to COMMIT_MESSAGE_DIRS. A commit that also reads a message from a file
# (-F/--file) is skipped: its source is ambiguous. Option parsing stops at `--`, and the value of a
# non-message option that takes one (`--author -mx`) is consumed, not read as a message. A literal
# empty message is dropped (git ignores it when choosing the subject); one built from shell
# expansion cannot be measured statically, so it is recorded as empty (fail open for that
# paragraph only, never counting the literal `$(...)` text).
# _short_cluster_message WORD NEXT
# Read a short-option cluster such as -am, -amTEXT or -sm. Walks the letters like git's parser:
# boolean flags are skipped, `m` takes the rest of the word as its value (`-am'long title'` reaches
# here as `-amlong title`) or, when nothing follows it, the NEXT word. Sets _CLUSTER_VAL and
# _CLUSTER_EATS (1 when NEXT was consumed). Returns 1 when the cluster carries no message, or when
# a value-taking letter other than `m` comes first (its value hides everything after it).
_short_cluster_message() {
    local rest="${1#-}" ch
    _CLUSTER_VAL=''
    _CLUSTER_EATS=0
    while [[ -n "$rest" ]]; do
        ch="${rest:0:1}"
        rest="${rest:1}"
        case "$ch" in
            m)
                if [[ -n "$rest" ]]; then _CLUSTER_VAL="$rest"; else _CLUSTER_VAL="$2"; _CLUSTER_EATS=1; fi
                return 0 ;;
            C | c | t | S) return 1 ;;
        esac
    done
    return 1
}

_VALUE_OPTS=' --author --date -C --reuse-message -c --reedit-message -t --template --fixup --squash --cleanup --pathspec-from-file '
_collect_commit_messages() {
    local i w val skip=0
    local -a msgs=()

    _words_invoke_commit || return 0
    for ((i = _COMMIT_ARGS_FROM; i < ${#_CMD_WORDS[@]}; i++)); do
        w="${_CMD_WORDS[i]}"
        val=''
        [[ "$w" == "--" ]] && break
        if [[ "$_VALUE_OPTS" == *" $w "* ]]; then i=$((i + 1)); continue; fi
        case "$w" in
            -F | --file | --file=* | -F?*) skip=1; continue ;;
            -m | --message) val="${_CMD_WORDS[i + 1]:-}"; i=$((i + 1)) ;;
            --message=*) val="${w#--message=}" ;;
            --*) continue ;;
            -?*) _short_cluster_message "$w" "${_CMD_WORDS[i + 1]:-}" || continue
                 val="$_CLUSTER_VAL"; i=$((i + _CLUSTER_EATS)) ;;
            *) continue ;;
        esac
        [[ -n "$val" ]] || continue
        [[ "$val" == *'$'* || "$val" == *'`'* ]] && val=''
        msgs+=("$val")
    done

    ((skip)) && return 0
    ((${#msgs[@]})) || return 0
    COMMIT_MESSAGE_SETS+=("$(IFS="$_MSG_SEP"; printf '%s' "${msgs[*]}")")
    COMMIT_MESSAGE_DIRS+=("$COMMIT_COMMAND_GIT_DIR")
    COMMIT_MESSAGE_UNRESOLVED+=("$COMMIT_COMMAND_GIT_DIR_UNRESOLVED")
}

# commit_inline_messages COMMAND
# Heredoc bodies are data, never commands, so they are dropped before parsing.
# Fill the global array COMMIT_MESSAGE_SETS with one element per `git commit` in COMMAND (a script
# body included) that carries inline -m messages: the messages joined by `_MSG_SEP` (\x1f). The
# first message is the title, the rest are body paragraphs. COMMIT_MESSAGE_DIRS holds each commit's
# `git -C` directory and COMMIT_MESSAGE_UNRESOLVED its unresolved flag, index for index. The sets
# of plain commits come in execution order; a commit opened from a substitution or a `-c` string
# comes after them. COMMIT_COMMAND_GIT_DIR and its UNRESOLVED / REASON are preserved.
commit_inline_messages() {
    local saved_dir="$COMMIT_COMMAND_GIT_DIR" saved_unres="${COMMIT_COMMAND_GIT_DIR_UNRESOLVED:-0}"
    local saved_reason="${COMMIT_COMMAND_GIT_DIR_REASON:-}"
    COMMIT_MESSAGE_SETS=()
    COMMIT_MESSAGE_DIRS=()
    COMMIT_MESSAGE_UNRESOLVED=()
    local stripped unwrapped k j dup nfirst
    local -a first_sets first_dirs first_unres used
    stripped="$(printf '%s' "$1" | _strip_heredoc_bodies)"
    _for_each_command "$stripped" _collect_commit_messages
    # A commit inside `FOO=$(..)` or a `-c` string is a second reading (#1177). It also re-reads every
    # plain commit, so each of its sets first consumes ONE equal set of the first reading (a multiset,
    # or `su -c 'git commit -m x; git commit -m x'` would collapse into one); what is left over came from
    # inside the opened-up text, and loses its directory.
    _unwrap_exec "$stripped"
    unwrapped="$_CCM_UNWRAPPED"
    if [[ "$unwrapped" != "$stripped" ]]; then
        first_sets=(${COMMIT_MESSAGE_SETS[@]+"${COMMIT_MESSAGE_SETS[@]}"}) first_dirs=(${COMMIT_MESSAGE_DIRS[@]+"${COMMIT_MESSAGE_DIRS[@]}"}) first_unres=(${COMMIT_MESSAGE_UNRESOLVED[@]+"${COMMIT_MESSAGE_UNRESOLVED[@]}"})
        nfirst=${#first_sets[@]} used=()
        COMMIT_MESSAGE_SETS=() COMMIT_MESSAGE_DIRS=() COMMIT_MESSAGE_UNRESOLVED=()
        _for_each_command "$unwrapped" _collect_commit_messages
        for k in "${!COMMIT_MESSAGE_SETS[@]}"; do
            dup=0
            for ((j = 0; j < nfirst; j++)); do
                [[ -z "${used[j]:-}" && "${first_sets[j]}" == "${COMMIT_MESSAGE_SETS[k]}" && "${first_dirs[j]}" == "${COMMIT_MESSAGE_DIRS[k]}" ]] || continue
                used[j]=1 dup=1
                break
            done
            # The same commit re-read without the prefix words the rewrite cut off (`GIT_DIR=$(..) git
            # -C rel commit`) keeps its message but not its directory: a second pass matches on the set alone.
            for ((j = 0; !dup && j < nfirst; j++)); do
                [[ -z "${used[j]:-}" && "${first_sets[j]}" == "${COMMIT_MESSAGE_SETS[k]}" ]] || continue
                used[j]=1 dup=1
            done
            ((dup)) && continue
            # Left over: seen only inside the opened-up text, cut off from any `cd` or prefix before it.
            COMMIT_MESSAGE_DIRS[k]='' COMMIT_MESSAGE_UNRESOLVED[k]=1
            first_sets+=("${COMMIT_MESSAGE_SETS[k]}"); first_dirs+=("${COMMIT_MESSAGE_DIRS[k]}"); first_unres+=("${COMMIT_MESSAGE_UNRESOLVED[k]}")
        done
        COMMIT_MESSAGE_SETS=(${first_sets[@]+"${first_sets[@]}"}) COMMIT_MESSAGE_DIRS=(${first_dirs[@]+"${first_dirs[@]}"}) COMMIT_MESSAGE_UNRESOLVED=(${first_unres[@]+"${first_unres[@]}"})
    fi
    # shellcheck disable=SC2034  # read by the hooks that source this file
    COMMIT_COMMAND_GIT_DIR="$saved_dir" COMMIT_COMMAND_GIT_DIR_UNRESOLVED="$saved_unres" COMMIT_COMMAND_GIT_DIR_REASON="$saved_reason"
    return 0
}
