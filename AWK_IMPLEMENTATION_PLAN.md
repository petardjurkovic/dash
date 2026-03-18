# AWK Implementation Plan

Source specification: [lib/src/awk_specification.txt](/Users/petar/Documents/dash/lib/src/awk_specification.txt)  
Current implementation: [lib/src/awk.dart](/Users/petar/Documents/dash/lib/src/awk.dart)

Legend:
- `[x]` implemented in Dash AWK today
- `[ ]` still needed for POSIX awk parity from the specification

## Suggested Implementation Order

1. Finish the missing AWK I/O forms: `expr | getline`, `print` / `printf | expr`, `fflush()`, and the related stream lifetime rules.
2. Add the remaining POSIX arithmetic built-ins and tighten `printf` parity.
3. Tighten parser, regex, splitting, and multiline edge cases against the spec and host `awk`.
4. Implement assignment operands and full `ARGV`-driven input iteration so `ARGC` / `ARGV` mutations affect future input processing.
5. Expand the differential test corpus until every section below is either checked off or intentionally documented as non-goal behavior.

## Checklist

### 1. Command-Line Interface and Execution Model

- [x] Resolve `awk` as an internal Dash command.
- [x] Support `awk 'program' [file ...]`.
- [x] Support `-F sep`.
- [x] Support one or more `-f progfile` options.
- [x] Support `-v name=value`.
- [x] Read from standard input when no file operands are supplied.
- [x] Read from standard input when a file operand is `-`.
- [x] Support assignment operands interleaved with file operands.
- [x] Process file operands by iterating `ARGV` after `BEGIN`, instead of front-loading all inputs.
- [x] Allow `ARGC` / `ARGV` mutations to affect future input processing as required by the spec.
- [ ] Match POSIX diagnostics and exit behavior for all option and operand failures.

### 2. Program Structure, Patterns, and Actions

- [x] Parse and execute `BEGIN` rules.
- [x] Parse and execute ordinary pattern-action rules.
- [x] Parse and execute `END` rules.
- [x] Support expression patterns.
- [x] Support range patterns `expr1, expr2`.
- [x] Support omitted actions as implicit `{ print }`.
- [x] Support block actions with nested statement lists.
- [x] Support `if` / `else`.
- [x] Support `while`.
- [x] Support `for (init; cond; update)`.
- [x] Support `for (name in array)`.
- [x] Support `break`.
- [x] Support `continue`.
- [x] Support `next`.
- [x] Support `nextfile`.
- [x] Support `exit [expr]`.
- [x] Support `return [expr]`.
- [x] Support `delete array[index]`.
- [x] Support `delete array`.
- [x] Support `do statement while (expr)`.
- [x] Enforce spec validity rules for `next`, `nextfile`, and `return` in invalid contexts.
- [x] Support the targeted control-flow newline and statement-separator cases validated against host `awk`, including newline bodies and `else` binding after separators.
- [x] Tighten parser edge cases around reserved words in grammar positions, function boundaries, and regex-vs-division disambiguation.

### 3. Expressions and Operators

- [x] Support numeric literals.
- [x] Support string literals.
- [x] Support regex literals.
- [x] Support field references like `$0`, `$1`, and `$(expr)`.
- [x] Support scalar variable references and assignments.
- [x] Support associative array references and assignments.
- [x] Support multi-dimensional array keys via `SUBSEP`.
- [x] Support unary `+`, unary `-`, and logical `!`.
- [x] Support concatenation by adjacency.
- [x] Support `+`, `-`, `*`, `/`, and `%`.
- [x] Support `<`, `<=`, `!=`, `==`, `>`, and `>=`.
- [x] Support `~` and `!~`.
- [x] Support `expr in array`.
- [x] Support `&&` and `||`.
- [x] Support `=`, `+=`, `-=`, `*=`, `/=`, `%=`, and `^=`.
- [x] Support function calls.
- [x] Support exponentiation `^`.
- [x] Support exponentiation assignment `^=`.
- [x] Support the conditional operator `expr1 ? expr2 : expr3`.
- [x] Support postfix `expr++` and `expr--`.
- [x] Support prefix `++expr` and `--expr`.
- [x] Support parenthesized multi-dimensional membership checks like `(a, b) in arr`.
- [x] Match POSIX numeric-string propagation and comparison rules in the currently supported execution model, including external-input numeric strings, `ARGV`, `ENVIRON`, `CONVFMT`, and `OFMT`.
- [ ] Match locale-sensitive numeric parsing and string comparison rules where required by the spec.

### 4. Variables, Fields, and Special Variables

- [x] Support `$0` reads and writes.
- [x] Support `$n` reads and writes.
- [x] Recompute fields when `$0` changes.
- [x] Recompute `$0` when fields change.
- [x] Grow `NF` and create intervening fields when assigning past the current last field.
- [x] Expose `FS`.
- [x] Expose `RS`.
- [x] Expose `OFS`.
- [x] Expose `ORS`.
- [x] Expose `NF`.
- [x] Expose `NR`.
- [x] Expose `FNR`.
- [x] Expose `FILENAME`.
- [x] Expose `RSTART`.
- [x] Expose `RLENGTH`.
- [x] Expose `SUBSEP`.
- [x] Support `RS=""` blank-line record mode.
- [x] Expose `ARGC`.
- [x] Expose `ARGV`.
- [x] Expose `ENVIRON`.
- [x] Expose `CONVFMT`.
- [x] Expose `OFMT`.
- [x] Match POSIX uninitialized-value behavior more exactly for scalars, array elements, and fields in the current Dash AWK value model.
- [x] Match POSIX numeric-string propagation from external input, fields, `ENVIRON`, `ARGV`, and assignments in the currently supported execution model.
- [x] Tighten `RS` semantics for the implemented multi-character and regex-valued separator cases, including zero-length-match handling and trailing-separator EOF behavior.
- [x] Tighten `FS` semantics for the validated POSIX-style single-character, regex, and blank-line-mode newline interactions.
- [x] Enforce the supported spec restrictions on reusing names across globals, arrays, functions, parameters, and special variables.

### 5. Regular Expressions and Splitting

- [x] Support regex literals used as patterns.
- [x] Support string-valued dynamic regex operands.
- [x] Treat a bare regex expression as matching against `$0`.
- [x] Support default whitespace splitting when `FS == " "`.
- [x] Support regex-based field splitting.
- [x] Support `split(s, a[, fs])`.
- [x] Match POSIX-style ERE escape handling more exactly for the supported non-locale-sensitive subset, including escaped metacharacters, octal escapes, and dynamic-regex reuse across `~`, `!~`, `split()`, `FS`, and regex-valued `RS`.
- [x] Match POSIX lexical handling of backslash-newline between tokens.
- [x] Support multi-character and regex-valued `RS` in Dash AWK's current execution model.
- [x] Keep record-separator text out of `$0` and record-scoped regex operations in the supported `RS` model.
- [x] Tighten the currently supported `FS` / `RS` splitting corner cases validated against host `awk`.

### 6. Output Statements and Redirections

- [x] Support `print`.
- [x] Support empty `print` as `print $0`.
- [x] Support `printf`.
- [x] Support `print ... > file`.
- [x] Support `print ... >> file`.
- [x] Support `printf ... > file`.
- [x] Support `printf ... >> file`.
- [x] Reuse open file redirections by identical string value.
- [x] Support `close(expr)` for file-based input and output handles.
- [x] Support `print ... | command`.
- [x] Support `printf ... | command`.
- [x] Reuse open pipe redirections by identical string value.
- [x] Make `close(expr)` close pipe streams with POSIX-like lifecycle behavior in Dash's buffered pipe model.
- [x] Make `print` convert numbers using `OFMT` instead of generic internal conversion.
- [x] Support `printf` `*` width and precision in the current formatting model.
- [x] Tighten the supported `printf` conversion handling, including `%e`, `%E`, `%u`, sign and alternate-form flags, and integer precision-zero corner cases.
- [x] Add `fflush([expr])`.

### 7. Built-In Functions

#### Arithmetic Functions

- [x] `atan2(y, x)`
- [x] `cos(x)`
- [x] `sin(x)`
- [x] `exp(x)`
- [x] `log(x)`
- [x] `sqrt(x)`
- [x] `int(x)`
- [x] `rand()`
- [x] `srand([expr])`

#### String Functions

- [x] `gsub(ere, repl[, in])`
- [x] `index(s, t)`
- [x] `length()`
- [x] `length(array)`
- [x] `match(s, ere)` basic behavior
- [x] `split(s, a[, fs])`
- [x] `sprintf(fmt, ...)`
- [x] `sub(ere, repl[, in])`
- [x] `substr(s, m[, n])`
- [x] `tolower(s)`
- [x] `toupper(s)`
- [x] Tighten `sub` / `gsub` replacement semantics for supported backslash and ampersand corner cases.
- [x] Tighten `match()` state updates and edge cases for the supported POSIX two-argument behavior, and make the existing Dash array-target extension clear/populate state consistently.

#### Input, Output, and General Functions

- [x] `close(expr)` basic file-handle behavior
- [x] `getline`
- [x] `getline var`
- [x] `getline [var] < expr`
- [x] `system(expr)`
- [x] `expr | getline`
- [x] `expr | getline var`
- [x] `fflush([expr])`
- [x] Return `-1`, `0`, and `1` for `getline` open-error, EOF, and success cases in the supported file, pipe, and main-input models.
- [x] Reopen file and pipe handles from the start after `close(expr)` in the supported `getline` and AWK-pipe model.
- [x] Tighten and validate stream reuse and close behavior for the supported file and pipe handles opened by `getline`, `print`, and `printf`.

### 8. User-Defined Functions

- [x] Parse `function name(args) { ... }`.
- [x] Allow function use before definition.
- [x] Support recursion.
- [x] Pass scalar arguments by value.
- [x] Pass array arguments by reference.
- [x] Support local parameter frames and returned values.
- [x] Match POSIX behavior for excess formal parameters used as local scalars.
- [x] Match POSIX behavior for excess formal parameters used as local arrays.
- [x] Preserve caller parameter values exactly across nested calls except for referenced arrays.
- [x] Enforce function / variable / parameter naming conflict rules from the spec.

### 9. AWK-Level I/O, Environment, and Process Model

- [x] Read named input files.
- [x] Read standard input through the Dash descriptor model.
- [x] Resolve `-f` program files relative to Dash's working directory.
- [x] Run `system()` with Dash's working directory and process environment.
- [x] Expose the initial process environment as `ENVIRON`.
- [x] Keep AWK command-pipe environment semantics aligned with the initial environment snapshot required by the spec in the current Dash runtime model.
- [x] Support AWK output pipes and input pipes as part of the AWK runtime instead of only through Dash shell pipelines.
- [ ] Distinguish assignment operands from file operands during `ARGV` iteration.

### 10. Differential Testing and Compatibility Tracking

- [x] Maintain direct Dash tests for the implemented AWK subset.
- [x] Maintain host-AWK differential tests for the implemented subset.
- [ ] Expand the host-AWK differential corpus to cover every checklist section above.
- [ ] Add dedicated regression groups for parser edge cases, numeric-string coercion, `ARGC` / `ARGV`, and AWK-level pipes.
- [ ] Document any intentional non-POSIX behavior separately from still-pending work.
