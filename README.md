# dash

`dash` is a Bash-like interpreter written in Dart.

The current implementation can already run substantial Bash-style scripts, with the remaining gaps called out below:

- simple commands with arguments
- shell-style words with single quotes, double quotes, escapes, field splitting, and parameter expansion such as `$0`, `$VAR`, `$1`, `$#`, `$@`, `$*`, `$?`, `${name:-default}`, `${name:=default}`, `${name:+alt}`, `${name:?message}`, `${name[index]}`, and `${#name}`
- ANSI-C quoted strings with Bash-style escape decoding and localized `$"..."` strings via `gettext`
- tilde expansion for `~`, `~/...`, `~+`, and `~-`
- brace expansion for comma lists and simple numeric/alphabetic sequences like `{a,b}` and `{1..3}`
- arithmetic expansion with `$(( ... ))`
- command substitution with `$(...)`
- process substitution with `<(...)` and `>(...)`, including concurrent producers and redirection forms like `< <(...)`
- leading variable assignments such as `NAME=value command`
- assignment-only statements such as `NAME=value`
- redirections with `<`, `>`, `>|`, `>>`, `&>>`, `<>`, `&>`, `2>`, `2>>`, `2>&1`, general `<&word` / `>&word` descriptor duplication, descriptor allocation via `{name}>...`, `{name}<>...`, `{name}>&-`, command-scoped and persistent extra descriptors, `>&2`, `>&-`, `<&-`, `<<`, `<<-`, and `<<<`
- external child descriptor materialization for inherited extra fds, including current-view readable descriptors, reconciled write/read-write file resources, and pipeline/stdin/stdout duplication for child-visible extra descriptors
- pipelines with `|`, including grouped/subshell pipeline stages, isolated builtin/function pipeline state, streamed external-command pipelines, and interpreter-managed concurrent pipe execution for builtin, function, grouped, and subshell stages
- short-circuit lists with `&&`, `||`, and `!`
- `[[ ... ]]` conditionals with logical operators, pattern matching, regex matching, string comparison, and the test-style unary/binary operators supported by `test`
- arithmetic statements with `(( ... ))`
- command sequencing with `;` or newlines
- grouped commands with `{ ... }`
- subshells with `( ... )`
- background commands with `&`, plus `jobs`, `wait`, `fg`, and `bg` with Dash-managed job tracking, `jobs -l` / `-p` / `-r` / `-s`, interactive foreground stop/resume handling, and queued job notifications
- shell aliases via `alias` / `unalias`, `command -v` / `type` alias lookup, and `expand_aliases`
- shell functions with positional parameters
- `if` / `elif` / `else` / `fi`
- `for` / `do` / `done`, including arithmetic `for (( init; test; update ))`
- `while` / `do` / `done`
- `until` / `do` / `done`
- `case` / `in` / `esac`, including `;;`, `;&`, and `;;&` clause terminators
- loop control with `break` and `continue`
- pathname globbing for unquoted words with `*`, `?`, and `[...]`, plus `shopt`-controlled `dotglob`, `failglob`, `nocaseglob`, and `nullglob`
- shell/script positional parameters and `dash -c` / script argv wiring
- shared shell session state for interactive history, `!` expansion, `history`, `fc`, disabled builtins, and cumulative `times` accounting
- shell options across the Bash `set` / `set -o` table, with runtime support for `allexport`, `errexit`, `history`, `histexpand`, `ignoreeof`, `noclobber`, `noexec`, `noglob`, `nounset`, `onecmd`, `physical`, `pipefail`, `verbose`, and `xtrace`, plus interpreter-managed `umask`, `ulimit`, and `suspend`, stateful `emacs` / `vi` mode selection, and `shopt` support for `dotglob`, `expand_aliases`, `failglob`, `nocaseglob`, `noexpand_translation`, `nullglob`, `sourcepath`, and `-o` shell-option bridging
- `test` / `[` expressions with `!`, `-a`, `-o`, grouping via `\(` / `\)`, string comparisons, integer comparisons, common and rarer file predicates, `-nt`, `-ot`, `-ef`, `-N`, `-O`, `-G`, `-R`, `-v`, and `test -o option`
- shell function export/import for child processes via `export -f`
- expanded indexed-array and nameref support via `declare -a`, `declare -A`, `declare -n`, assignment-form array literals like `name=(a b)` and `name=([key]=value)`, compound array arguments and appends for `declare` / `local`, builtin element assignments like `declare arr[1]=x`, `declare -A map[key]=value`, and `local arr[1]=x`, `name[index]=value`, `name[index]+=value`, `name+=(...)`, dynamic subscripts like `name[$i]`, negative indexed lookups like `${name[-1]}`, `${name[index]}`, `${name[@]}`, `${name[*]}`, `${!name[@]}`, `${!name[*]}`, mixed-word array expansion like `"x${name[@]}y"`, `${name[@]:offset:length}`, element-wise `${name[@]#pattern}` / `${name[@]##pattern}` / `${name[@]%pattern}` / `${name[@]%%pattern}`, associative bare-name element-zero semantics, array-aware `test -v`, and `declare -p`
- advanced parameter operators including substring slicing, indirect expansion, pattern removal/replacement, and case conversion via `${!name}`, `${name:offset:length}`, `${name#pattern}`, `${name##pattern}`, `${name%pattern}`, `${name%%pattern}`, `${name/pattern/repl}`, `${name//pattern/repl}`, `${name/#pattern/repl}`, `${name/%pattern/repl}`, `${name^}`, `${name^^}`, `${name,}`, and `${name,,}`
- `${parameter@operator}` support for `${name@Q}`, `${name@E}`, `${name@P}`, `${name@A}`, `${name@a}`, `${name@K}`, `${name@k}`, `${name@U}`, `${name@u}`, and `${name@L}`, plus indirect name sets like `${!prefix*}` and `${!prefix@}`
- builtins: `:`, `.`, `[`, `alias`, `bg`, `break`, `builtin`, `caller`, `cd`, `command`, `continue`, `declare`, `dirs`, `disown`, `echo`, `enable`, `env`, `eval`, `exec`, `exit`, `export`, `fc`, `fg`, `getopts`, `hash`, `help`, `history`, `jobs`, `kill`, `let`, `local`, `mapfile`, `popd`, `printf`, `pushd`, `pwd`, `read`, `readarray`, `return`, `set`, `shift`, `shopt`, `source`, `test`, `times`, `trap`, `true`, `false`, `type`, `unalias`, `unset`, `wait`
- internal tools: `grep` with stdin/file input, `-E`, `-F`, `-P` (Dart-RegExp-backed subset), `-i`, `-n`, `-v`, `-c`, `-q`, `-s`, `-e`, `-f`, `-w`, `-x`, `-o`, `-b`, `-Z`, `-z`, BSD-style `-U`, `-J`, and `-M`, filename/list controls `-H`, `-h`, `-l`, `-L`, match limiting via `-m`, context output `-A`, `-B`, `-C`, directory controls via `-d` / `--directories`, stdin relabeling via `--label`, recursive search via `-r` / `-R` with `--include`, `--exclude`, `--exclude-from`, and `--exclude-dir`, binary/text handling via `-a`, `-I`, and `--binary-files=...`, output controls via `--null`, `--null-data`, `--color=...`, and `--line-buffered`, plus GNU-style NUL-delimited record matching and byte-offset prefixes; `awk` with `-F`, `-f`, `-v`, interleaved assignment operands and ARGV-driven input iteration over stdin/file operands, `BEGIN` / main / `END` rules, regex, expression, and range patterns, default pattern-action printing, `print`, `printf`, file redirection with `>` / `>>`, AWK-level pipe I/O via `print ... | command`, `printf ... | command`, `expr | getline [var]`, `close(expr)`, and `fflush([expr])`, `if`, `while`, `do ... while`, classic `for`, `for (key in array)`, `break`, `continue`, `next`, `nextfile`, `return`, `exit`, `delete`, `getline`, user-defined `function name(args) { ... }`, variable assignment, associative array element assignment/lookup and membership via `in`, arithmetic and comparison expressions including `?:`, `^`, `^=`, and pre/post `++` / `--`, `printf` `*` width/precision, AWK arithmetic built-ins `atan2`, `cos`, `sin`, `exp`, `log`, `sqrt`, `rand`, and `srand`, `$0` / `$n`, `NF`, `NR`, `FNR`, `FILENAME`, `RSTART`, `RLENGTH`, `FS`, regex-valued `RS`, `OFS`, `ORS`, `SUBSEP`, `ARGC`, `ARGV`, `ENVIRON`, `CONVFMT`, `OFMT`, field rebuilds after `$0` / `$n` assignment, numeric-string-aware coercion/comparison in the currently supported POSIX-style execution model, octal string/ERE escapes, backslash-newline continuations, and built-ins `length`, `substr`, `split`, `sub`, `gsub`, `index`, `match`, `tolower`, `toupper`, `int`, `sprintf`, `close`, `fflush`, and `system`; plus `sed` with stdin/file input, `-n`, `-e`, `-f`, `-E` / `-r`, and `-i` / `-iSUFFIX`, cumulative numeric/`$`/regex/range addresses, grouped blocks with `!`, multiline pattern-space commands `N`, `D`, `P`, hold-space commands `h`, `H`, `g`, `G`, `x`, labels plus `b` / `t` branching, side-effect commands `r`, `w`, `y`, `=`, `l` with BSD-style escaping and wrapping, and `p`, `d`, `s`, `q`, `n`, `a`, `i`, `c`, including supported `s` flags `g`, `i` / `I`, `p`, `w`, and numeric occurrence selection, all with `command -v` / `type` lookup as Dash-resolved internal commands
- signal traps for shell events `DEBUG`, `EXIT`, `ERR`, and `RETURN`, plus watchable POSIX signals `HUP`, `INT`, `TERM`, `USR1`, `USR2`, and `WINCH`
- `TIMEFORMAT`-driven `time` output formatting with Bash-style `%R`, `%U`, `%S`, `%E`, `%P`, and `%%`
- readline-style in-process editing with cursor motion, delete/backspace, kill-to-start/end, kill-word, yank, transpose, word motion, Home/End/Delete escape handling, PS1/PS2 prompts, and multiline continuation for incomplete commands
- external process execution

Still missing or intentionally out of scope:

- full Bash grammar/compatibility parity: the major syntax families are present, but there are still parser edge cases around alias boundaries, multiline continuations, heredoc/compound separators, and other Bash-specific quirks
- long-tail expansion compatibility: fuller locale-translation behavior, remaining `${parameter@operator}` details, ANSI-C quoting corner cases, and the remaining parameter-expansion ordering/quoting differences
- long-tail array compatibility: remaining sparse indexed-array quirks, associative-array corner cases, and deeper arithmetic-subscript parity across all supported assignment/builtin forms
- full builtin parity: most high-value script-facing builtins are present, but there are still Bash catalog gaps and output/option edge cases for some existing builtins
- full fd/runtime parity for external children: deeper `<>` corner cases, fuller `umask` / `ulimit` effects on spawned processes, and true OS-level shared open-file-description semantics are not modeled exactly
- exact stream fidelity: non-external pipeline stages use Dash-managed concurrent pipes rather than kernel pipes, so byte-exact interleaving and every Bash stream edge case are not guaranteed
- full job control remains out of scope by design: Dash only tracks processes it started, does not inspect arbitrary OS process state, and does not perform real process-group or tty handoff
- `time` and `times` are interpreter-managed and wall-clock-based; they do not use OS CPU/resource accounting
- trap support covers shell events and a watchable signal subset, but not full Bash signal/trap semantics for arbitrary signals or job-control delivery
- readline compatibility is still partial: the in-process editor supports history, word motion, kill/yank/transpose, and multiline continuation, but it is not full GNU Readline behavior

Run a command:

```bash
~/develop/flutter/bin/cache/dart-sdk/bin/dart run bin/dash.dart -c 'echo "hello from $PWD"'
```

Start the REPL:

```bash
~/develop/flutter/bin/cache/dart-sdk/bin/dart run bin/dash.dart
```
