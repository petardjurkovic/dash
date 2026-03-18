import 'dart:io';

import 'package:dash/dash.dart';
import 'package:test/test.dart';

void main() {
  final bool hasBash = File('/bin/bash').existsSync();
  final bool hasAssociativeArrays = hasBash
      ? _bashSupports('declare -A map=([key]=value)')
      : false;
  final bool hasParameterAtOperators = hasBash
      ? _bashSupports(r'''value=hello; test "${value@Q}" = "'hello'"''')
      : false;
  final bool hasGrep = hasBash
      ? _bashSupports('command -v grep >/dev/null 2>&1')
      : false;
  final bool hasBzip2 = hasBash
      ? _bashSupports('command -v bzip2 >/dev/null 2>&1')
      : false;
  final bool hasLzma = hasBash
      ? _bashSupports('command -v lzma >/dev/null 2>&1')
      : false;
  final bool hasAwk = hasBash
      ? _bashSupports('command -v awk >/dev/null 2>&1')
      : false;
  final bool hasSed = hasBash
      ? _bashSupports('command -v sed >/dev/null 2>&1')
      : false;

  group('bash differential', skip: !hasBash, () {
    test('matches bash for parameter defaulting and null handling', () async {
      await _assertDashMatchesBash(r'''
EMPTY=
printf '<%s>\n' "${MISSING:-fallback}" "${EMPTY:-fallback}" "${EMPTY-fallback}"
''');
    });

    test(
      'matches bash for scalar and array fallback behavior around unset and null values',
      () async {
        await _assertDashMatchesBash(r'''
EMPTY=
arr=()
printf '<%s>\n' "${MISSING-fallback}" "${EMPTY-fallback}" "${arr-fallback}" "${arr[@]-fallback}" "${arr[@]:-fallback}"
''');
      },
    );

    test('matches bash for array slicing and pattern trimming', () async {
      await _assertDashMatchesBash(r'''
arr=(alpha beta gamma)
printf '<%s>\n' "${arr[@]:1:2}" "${arr[@]#a}" "${arr[@]%a}"
''');
    });

    test(
      'matches bash for quoted and unquoted array expansion including mixed-word forms',
      () async {
        await _assertDashMatchesBash(r'''
arr=(zero "" "two words")
count() {
  printf '<%s>\n' "$#"
  for item; do
    printf '[%s]\n' "$item"
  done
}
count "${arr[@]}"
count ${arr[@]}
count "x${arr[@]}y"
count x${arr[@]}y
''');
      },
    );

    test(
      'matches bash when scalar variables are expanded through array-style operators',
      () async {
        await _assertDashMatchesBash(r'''
value='two words'
printf '<%s>\n' "${value[@]}" "${value[*]}" "${!value[@]}" "${#value[@]}"
printf '<%s>\n' "${value[@]:1:3}" "${value[@]/ /_}" "${value[@]#two }"
''');
      },
    );

    test(
      'matches bash for array-style transforms on unset and empty arrays',
      () async {
        await _assertDashMatchesBash(r'''
unset missing
empty=()
printf '<%s>\n' "${!missing[@]}" "${missing[@]#x}" "${missing[@]:1:1}" "${#missing[@]}"
printf '<%s>\n' "${!empty[@]}" "${empty[@]#x}" "${empty[@]:1:1}" "${#empty[@]}"
''');
      },
    );

    test(
      'matches bash for arithmetic subscripts in assignment, local, unset, and parameter lookup',
      () async {
        await _assertDashMatchesBash(r'''
arr=(zero one two)
declare arr[1+2]=three
printf '<%s>\n' "${arr[3]}" "${!arr[@]}"
unset "arr[1+1]"
printf '<%s>\n' "${#arr[@]}" "${arr[2]-missing}"
f() {
  local local_arr
  local_arr[1+1]=ok
  printf '<%s>\n' "${local_arr[2]}"
}
f
''');
      },
    );

    test(
      'matches bash for ANSI-C quoting escapes that are within the supported subset',
      () async {
        await _assertDashMatchesBash(r'''
printf '<%s>\n' $'bell:\a tab:\t esc:\e slash:\\ quote:\''
''');
      },
    );

    test('matches bash for brace expansion and indirect expansion', () async {
      await _assertDashMatchesBash(r'''
name=target
target=value
printf '<%s>\n' "${!name}" file{1..3} {x,y}
''');
    });

    test(
      'matches bash for parser boundaries already in scope around nested expansions',
      () async {
        await _assertDashMatchesBash(r'''
fallback=inner
value=
printf '<%s>\n' "${value:-${fallback:-missing}}"
printf '<%s>\n' "$(printf 'a\nb\n' | tail -n 1)"
''');
      },
    );

    test(
      'matches bash for alias expansion in case clause command bodies',
      () async {
        await _assertDashMatchesBash(r'''
shopt -s expand_aliases
alias hi='echo hello'
eval 'case foo in
  foo) hi ;;
esac'
''');
      },
    );

    test(
      'matches bash for associative iteration order only when the host bash supports it',
      skip: !hasAssociativeArrays,
      () async {
        await _assertDashMatchesBash(r'''
declare -A map=([left]=red [right]=blue [middle]=green)
printf '<%s>\n' "${!map[@]}"
''');
      },
    );

    test(
      r'matches bash for supported ${parameter@operator} cases when the host bash supports them',
      skip: !hasParameterAtOperators,
      () async {
        await _assertDashMatchesBash(r'''
value='two words'
printf '<%s>\n' "${value@Q}" "${value@U}" "${value@L}"
''');
      },
    );

    test(
      'matches bash for the supported grep subset',
      skip: !hasGrep,
      () async {
        await _assertDashMatchesBash(r'''
printf 'alpha\nbeta\nAlpha Beta\n' > input.txt
grep -in alpha input.txt
printf 'aba\n' | grep -F -o a
''');
      },
    );

    test(
      'matches bash for supported grep flags, context output, binary handling, and recursive filters',
      skip: !hasGrep,
      () async {
        await _assertDashMatchesBash(r'''
printf 'alpha\nbeta\n' > single.txt
printf 'hit\nmiss\n' > first.txt
printf 'miss\n' > second.txt
printf 'a\nmatch1\nb\nc\nd\nmatch2\ne\n' > ctx.txt
printf 'keep\nmatch\nstay\n' > invert.txt
mkdir -p d/skip d/sub
printf 'hit\n' > d/root.txt
printf 'hit\n' > d/root.log
printf 'hit\n' > d/sub/child.txt
printf 'hit\n' > d/skip/ignored.txt
/usr/bin/printf 'x\0match\n' > bin.dat
grep -H -n alpha single.txt
grep -h hit first.txt second.txt
grep -l hit first.txt second.txt
grep -L hit first.txt second.txt
grep -m 1 -c match ctx.txt
grep -m 1 -v match invert.txt
grep -m 1 -n -B1 -A1 match ctx.txt
grep -n -C1 match ctx.txt
grep -r --include='*.txt' hit d > include.out
sort include.out
grep -r --exclude='*.log' hit d > exclude.out
sort exclude.out
grep -r --exclude-dir='skip' hit d > exclude_dir.out
sort exclude_dir.out
grep -I -c match bin.dat
grep -a -o match bin.dat
grep -s nope missing.txt
printf '<%s>\n' "$?"
''');
      },
    );

    test(
      'matches bash for grep labels, directory modes, and recursive symlink behavior',
      skip: !hasGrep,
      () async {
        await _assertDashMatchesBash(r'''
mkdir -p real
printf 'hit\n' > real/file.txt
rm -f linkdir linkfile.txt
ln -s real linkdir
ln -s real/file.txt linkfile.txt
printf 'hit\n' | grep --label=STDIN -H hit
grep -d skip hit real
printf '<%s>\n' "$?"
grep -d recurse hit real
printf '<%s>\n' "$?"
grep --directories=read hit real
printf '<%s>\n' "$?"
grep -r hit linkdir
printf '<%s>\n' "$?"
grep -R hit linkdir
printf '<%s>\n' "$?"
grep -r hit linkdir/
printf '<%s>\n' "$?"
grep -R hit linkdir/
printf '<%s>\n' "$?"
grep -r hit linkfile.txt
printf '<%s>\n' "$?"
grep -R hit linkfile.txt
printf '<%s>\n' "$?"
''');
      },
    );

    test(
      'matches bash for grep color, byte offsets, null separators, and null-data mode',
      skip: !hasGrep,
      () async {
        await _assertDashMatchesBash(r'''
printf 'alpha beta alpha\n' > text.txt
printf 'alpha\n' > one.txt
printf 'alpha\n' > two.txt
/usr/bin/printf 'aa\0bb\0aa\0' > records.bin
grep --color=always alpha text.txt
grep -b -n alpha text.txt
grep --null alpha one.txt two.txt
grep --null -l alpha one.txt two.txt
grep -z aa records.bin
grep -z -n -b aa records.bin
grep -z -o -b aa records.bin
grep --line-buffered alpha text.txt
grep --null-data aa records.bin
''');
      },
    );

    test(
      'matches bash for grep null-data edge cases',
      skip: !hasGrep,
      () async {
        await _assertDashMatchesBash(r'''
/usr/bin/printf 'aa\0bb\0\0cc\0' > records.bin
grep -z '^$' records.bin
grep -z -v '^$' records.bin
grep -z --null -l bb records.bin
grep -z -n -C1 bb records.bin
grep -z --binary-files=without-match bb records.bin
''');
      },
    );

    test(
      'matches bash for grep -U, -J, and -M on supported hosts',
      skip: !hasGrep || !hasBzip2 || !hasLzma,
      () async {
        await _assertDashMatchesBash(r'''
printf 'aa\n' > plain.txt
bzip2 -c plain.txt > plain.txt.bz2
lzma -c plain.txt > plain.txt.lzma
grep -U aa plain.txt
grep -J aa plain.txt
grep -J aa plain.txt.bz2
grep -M aa plain.txt.lzma
printf 'aa\n' | grep -J aa
printf '<%s>\n' "$?"
grep -M aa plain.txt
printf '<%s>\n' "$?"
''');
      },
    );

    test('matches bash for the supported awk subset', skip: !hasAwk, () async {
      await _assertDashMatchesBash(r'''
printf 'alpha beta\ngamma delta\n' | awk '{ print $1 }'
printf 'one:two\nthree:four\n' | awk -F: '{ print $2 }'
printf 'apple\npear\n' | awk '/^a/'
printf 'a|b|c|' | awk -v RS='|' '{ print $0 }'
printf 'left:right\n' | awk 'BEGIN { FS=":" } { print $2 }'
printf 'a b\n' | awk 'BEGIN { OFS=":" } { $2="x"; print }'
printf 'left 10\nskip 99\nbeta 20\n' | awk '
BEGIN {
  split("red blue", parts, " ")
  key = "second"
  colors["first"] = parts[1]
  colors[key] = substr(parts[2], 1, 3)
  text = "alpha beta alpha"
  sub(/beta/, "B", text)
  print length(text), text
  gcount = gsub(/alpha/, "X", text)
  printf "%s %s %d %s\n", colors["first"], colors[key], gcount, text
}
/skip/ { next }
NF > 1 {
  total = total + $2
  if ($2 > 10) {
    printf "%s:%d\n", $1, $2 + 5
  } else {
    print "low", $1
  }
  if ($1 == "beta" && $2 >= 20) {
    sub(/beta/, "B")
    print $1, $2
  }
}
END { printf "sum=%d\n", total }
'
printf 'a 1\nb 2\nc 3\n' | awk '
function scale(x, y) { return x * y }
$1 == "a", $1 == "b" { print "range", $1 }
{ sum += $2 }
END {
  nums["keep"] = 4
  nums["drop"] = 1
  delete nums["drop"]
  arr_sum = 0
  for (k in nums) {
    arr_sum += nums[k]
  }
  loop = 0
  for (i = 0; i < 5; i = i + 1) {
    if (i == 1) { continue }
    if (i == 4) { break }
    loop += i
  }
  while (sum < 8) {
    sum += 1
  }
  print ("drop" in nums), ("keep" in nums)
  print scale(arr_sum + loop, 2)
  print index("alphabet", "pha"), match("abc123", /[0-9]+/), RSTART, RLENGTH
  print tolower("AbC"), toupper("aBc"), int(3.8), sprintf("%04d", 7)
}'
printf 'side-a\nside-b\n' > awk.side
printf 'main1\nmain2\nmain3\n' | awk '
function mutate(arr, key, value, localv, extra) {
  arr[key] = value
  localv = "inner"
  extra = "tmp"
  return localv "-" arr[key]
}
BEGIN {
  print "first" > "awk.out"
  print "second" > "awk.out"
  printf "%s", "!" >> "awk.out"
  print system("printf system-ok > awk.system")
  rc = getline side < "awk.side"
  print rc, side
  close("awk.side")
  rc = getline side < "awk.side"
  print rc, side
}
NR == 1 {
  rc = getline extra
  print "extra", rc, extra
}
{ seen[NR] = $0 }
END {
  values["k"] = 1
  name = "outer"
  print mutate(values, "k", 7, name), name, values["k"]
  exit 3
}'
status=$?
printf 'FILE:\n'
cat awk.out
printf '\nSYSTEM:\n'
cat awk.system
printf '\nSTATUS:<%s>\n' "$status"
printf 'alpha one\nbeta two\n' > a.txt
printf 'gamma three\n' > b.txt
cat > prog.awk <<'EOF'
BEGIN { print prefix }
{ print FILENAME, FNR, NR, $1 }
END { print "done", NR }
EOF
awk -v prefix=start -f prog.awk a.txt b.txt
printf 'a1\na2\n' > first.txt
printf 'b1\nb2\n' > second.txt
awk '
BEGIN {
  i = 0
  total = 0
  do {
    total += ++i
  } while (i < 3)
  j = 2
  print (total == 6 ? "sum-ok" : "sum-bad"), j++, j, --j
  base = 2
  base ^= 3
  print base, 2 ^ 4
}
{
  print FILENAME, $0
  seen++
  nextfile
}
END {
  print "seen", seen
}
' first.txt second.txt
''');
    });

    test(
      'matches bash for awk special variables, formats, and numeric-string coercion',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
printf '000\nword\n' > vals.txt
TEST_NUM=000 awk '
BEGIN {
  print ARGC, ARGV[0], ARGV[1]
  print ENVIRON["TEST_NUM"] + 1
  literal = "000"
  external = ENVIRON["TEST_NUM"]
  copied = external
  CONVFMT = "%.2f"
  OFMT = "%.3f"
  number = 1.23456
  print (literal == 0), (external == 0), (copied == 0)
  print (literal ? "T" : "F"), (external ? "T" : "F")
  print number "", number
}
{
  value = $1
  print (value == 0), (value ? "T" : "F")
}
' vals.txt
''');
      },
    );

    test(
      'matches bash for awk pipes, fflush, arithmetic builtins, and parser/splitting edges',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
printf 'pipe-1\npipe-2\n' > awk.pipe.src
: > awk.pipe
printf 'a.b.c\n' | awk 'BEGIN \
{
  FS="."
  print "\141", ("abc" ~ /\141/)
}
{
  print NF, $1, $2, $3
}
END {
  cmd = "cat awk.pipe.src"
  rc = (cmd | getline line)
  print rc, line
  rc = (cmd | getline line)
  print rc, line
  rc = (cmd | getline line)
  print rc, line
  print close(cmd)
  print "alpha" | "cat >> awk.pipe"
  print "beta" | "cat >> awk.pipe"
  print fflush("cat >> awk.pipe")
  print "gamma" | "cat >> awk.pipe"
  print fflush()
  printf "%.3f %.3f %.3f %.3f %.3f\n", atan2(0, -1), cos(0), sin(0), log(exp(1)), sqrt(9)
  srand(7)
  first = rand()
  srand(7)
  second = rand()
  print (first == second), srand(11)
}
'
printf 'PIPE:\n'
cat awk.pipe
''');
      },
    );

    test(
      'matches bash for awk assignment operands, ARGV iteration, getline parity, printf star formatting, and regex RS handling',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
printf 'one\n' > first.txt
printf 'two\n' > second.txt
printf 'a::b::::c\n' > rs.txt
awk '
BEGIN {
  print "<BEGIN:" x ":" y ">"
}
{
  print FILENAME ":" FNR ":" NR ":" x ":" y ":" $0
}
END {
  print "<END:" x ":" y ">"
}
' x=1 first.txt y=2 second.txt
awk '
BEGIN {
  ARGV[1] = "first.txt"
  ARGV[2] = "second.txt"
  ARGC = 3
}
{
  print "ARGV", FILENAME, FNR, NR, $0
}
'
awk '
BEGIN {
  print (getline missing < "missing.txt")
  print (getline side < "first.txt"), side
  print (getline side < "first.txt"), side
  print close("first.txt")
  print (getline side < "first.txt"), side
  cmd = "printf '\''x\\ny\\n'\''"
  print (cmd | getline line), line
  print (cmd | getline line), line
  print (cmd | getline line), line
  print close(cmd)
  print (cmd | getline line), line
  print close(cmd)
  printf "[%*.*f][%*s][%.*s]\n", 8, 2, 3.14159, -6, "x", 3, "abcdef"
  print 1e2 + 3E-1
}
'
awk 'BEGIN { RS = "::+" } { printf "[%s]\n", $0 }' rs.txt
''');
      },
    );

    test(
      'matches bash for awk control-flow newlines, semicolon else binding, and regex-versus-division parsing',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
awk 'BEGIN {
  if (1)
    print "if-body"
  else
    print "if-else"
  if (1) print "semi-then"; else print "semi-else"
  for (i = 0; i < 2; i++)
    print "for", i
  while (0)
    print "while-body"
  x = 8 / 2 / 2
  print x
  print (/a/ ? 8 : 4) / 2
  r = /a/
  print r
}'
''');
      },
    );

    test(
      'matches bash for awk RS and FS edge cases plus function-array name restrictions',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
printf 'a::b\n' > fs-single.txt
printf '  a   b  \n' > fs-space.txt
printf 'a:b\nc:d\n\ne:f\n' > rs-blank.txt
printf 'aXYbXYc' > rs-multi.txt
printf 'aXXYbXXXYc' > rs-regex.txt
printf 'a::b::::c::' > rs-trailing.txt
printf 'abc\n' > rs-empty.txt
printf 'a::b\n' > rs-match.txt
awk 'BEGIN { FS=":" } { print NF, "<" $1 ">", "<" $2 ">", "<" $3 ">" }' fs-single.txt
awk 'BEGIN { FS=" " } { print NF, "<" $1 ">", "<" $2 ">", "<" $3 ">" }' fs-space.txt
awk 'BEGIN { RS=""; FS=":" } { print NF, "<" $1 ">", "<" $2 ">", "<" $3 ">", "<" $4 ">" }' rs-blank.txt
awk 'BEGIN { RS="XY" } { printf "[%s]\n", $0 }' rs-multi.txt
awk 'BEGIN { RS="X+Y" } { printf "[%s]\n", $0 }' rs-regex.txt
awk 'BEGIN { RS=":+" } { printf "[%s]\n", $0 }' rs-trailing.txt
awk 'BEGIN { RS=".*" } { print "rec", $0 } END { print "NR", NR }' rs-empty.txt
awk 'BEGIN { RS=":+" } /:+/ { print "match" } { print ($0 ~ /:+/), match($0, /:+/), RSTART, RLENGTH, "<" $0 ">" }' rs-match.txt
''');
      },
    );

    test(
      'matches bash for awk tuple membership and uninitialized scalar, array, and field semantics',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
printf 'a::b\n' | awk -F: '
BEGIN {
  a = 1
  b = 2
  pair[a, b] = 7
  print ((a, b) in pair), ((a, 3) in pair)
  print (x == ""), (x == 0), (x + 1), length(x)
  sparse[1] = 1
  print (sparse[2] == ""), (sparse[2] == 0), (sparse[2] + 1), length(sparse[2])
}
{
  print ($2 == ""), ($2 == 0), ($2 + 1), length($2)
}
'
printf 'a b\n' | awk '
{
  print ($3 == ""), ($3 == 0), ($3 + 1), length($3)
  $5 = 7
  print ($3 == ""), ($3 == 0), ($3 + 1), length($3)
}
'
''');
      },
    );

    test(
      'matches bash for awk ERE escape handling and tighter printf conversions',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
awk '
BEGIN {
  print (("a+b" ~ /a\+b/) ? 1 : 0), (("ab" ~ /a\+b/) ? 1 : 0)
  print (("a/b" ~ /a\/b/) ? 1 : 0), (("a\tb" ~ /a\tb/) ? 1 : 0), (("A" ~ /\101/) ? 1 : 0)
  print match("a+b", "a\\+b"), match("a/b", "a\\/b"), match("a\tb", "a\\tb")
  n = split("a+b", parts, "\\+")
  print n, parts[1], parts[2]
  printf "[%+d][% d][%#x][%#o][%.0d][%.0o][%.0x][%u][%e][%E]\n", 7, 7, 15, 15, 0, 0, 0, 15, 3.5, 3.5
  printf "[%#.0o][%#.0x][%05.3d][%-05d]\n", 0, 0, 12, 12
}'
''');
      },
    );

    test(
      'matches bash for awk replacement corner cases, match state updates, and stream handle reuse',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
awk '
BEGIN {
  s = "abc"; print sub(/b/, "\\&", s), "<" s ">"
  s = "abc"; print sub(/b/, "\\\\&", s), "<" s ">"
  s = "abc"; print sub(/b/, "\\\\\\&", s), "<" s ">"
  s = "abc"; print sub(/b/, "\\q", s), "<" s ">"
  s = "abc"; print sub(/b/, "\\\\q", s), "<" s ">"
  print match("abc", /x/), RSTART, RLENGTH
  print match("", //), RSTART, RLENGTH
  print match("abc", /$/), RSTART, RLENGTH
  print "x" > "f"
  print fflush("f")
  print close("f")
  print close("f")
  print (getline a < "f"), a
  print close("f")
  cmd = "printf a"
  print (cmd | getline x), x
  print close(cmd)
  print (cmd | getline y), y
  print close(cmd)
  print "b" | cmd
  print fflush(cmd)
  print close(cmd)
  print close(cmd)
}'
''');
      },
    );

    test(
      'matches bash for awk local formals and nested parameter preservation',
      skip: !hasAwk,
      () async {
        await _assertDashMatchesBash(r'''
awk '
function touch_scalar(x) { x = 9 }
function touch_array(a) { a["x"] = 7 }
function local_scalar(dummy, extra) {
  print (extra == ""), (extra + 0 == 0)
  extra = 4
  touch_scalar(extra)
  print extra
}
function local_array(dummy, extra) {
  touch_array(extra)
  print extra["x"]
}
function nested_scalar(value) {
  local = value
  touch_scalar(local)
  print local
}
function nested_array(items) {
  touch_array(items)
  print items["x"]
}
BEGIN {
  g = 12
  local_scalar()
  print g
  local_array()
  print g
  x = 5
  nested_scalar(x)
  print x
  arr["keep"] = 1
  nested_array(arr)
  print arr["x"], arr["keep"]
}'
''');
      },
    );

    test('matches bash for the supported sed subset', skip: !hasSed, () async {
      await _assertDashMatchesBash(r'''
printf 'alpha\nbeta\ngamma\n' > input.txt
cat > edit.sed <<'EOF'
1i\
before
s/a/A/g
2a\
after
EOF
cat > script.sed <<'EOF'
2,3c\
changed
EOF
sed -f edit.sed input.txt
printf 'a\nb\nc\n' | sed -n 'n;p'
printf 'a\nb\nc\nd\n' | sed -f script.sed
''');
    });

    test(
      'matches bash for sed hold space, branches, and cumulative addresses',
      skip: !hasSed,
      () async {
        await _assertDashMatchesBash(r'''
printf 'left\nright\n' | sed -n '1h;2g;p'
printf 'left\nright\n' | sed -n '1h;2H;2g;p'
cat > branch.sed <<'EOF'
s/foo/hit/
t done
s/.*/miss/
:done
p
EOF
cat > jump.sed <<'EOF'
b done
s/.*/no/
:done
s/.*/ok/
p
EOF
printf 'foo\nbar\n' | sed -n -f branch.sed
printf 'x\n' | sed -n -f jump.sed
printf 'a1\na2\n' > a.txt
printf 'b1\nb2\n' > b.txt
sed -n '3p' a.txt b.txt
''');
      },
    );

    test(
      'matches bash for sed grouped blocks and address negation',
      skip: !hasSed,
      () async {
        await _assertDashMatchesBash(r'''
printf 'a\nb\nc\nd\n' | sed -n '2,3!p'
printf 'x1\nx2\nx3\n' | sed -n '2,3{ s/x/X/; p; }'
''');
      },
    );

    test(
      'matches bash for sed multiline pattern-space commands',
      skip: !hasSed,
      () async {
        await _assertDashMatchesBash(r'''
printf 'a\nb\nc\n' | sed -n 'N;P;D'
printf 'a\nb\n' | sed -n 'N;p'
printf 'a\n' | sed 'N'
''');
      },
    );

    test(
      'matches bash for sed side-effect commands and supported option parity',
      skip: !hasSed,
      () async {
        await _assertDashMatchesBash(r'''
printf 'SIDE\n' > extra.txt
rm -f out.txt sub.txt
printf 'ab\tc\n' | sed '1r extra.txt'
printf 'ab\tc\n' | sed -n '1='
printf 'ab\tc\n' | sed -n 'l'
printf 'abc\n' | sed 'y/ab/xy/'
printf 'abc\n' | sed -n 'w out.txt'
cat out.txt
printf 'abc\n' | sed -n 's/a/A/pw sub.txt'
cat sub.txt
printf 'abab\n' | sed -n 's/a/A/2p'
printf '(a)\n' | sed 's/(a)/b/'
printf '(a)\n' | sed -E 's/(a)/b/'
printf 'a\n' > edit.txt
sed -i '' 's/a/b/' edit.txt
cat edit.txt
printf 'c\n' > backup.txt
sed -i.bak 's/c/d/' backup.txt
printf '<%s><%s>\n' "$(cat backup.txt)" "$(cat backup.txt.bak)"
''');
      },
    );

    test(
      'matches bash for sed l formatting, block separators, and BSD-style flag corners',
      skip: !hasSed,
      () async {
        await _assertDashMatchesBash(r'''
python3 -c "from pathlib import Path; Path('control.txt').write_bytes(bytes([97,12,98,11,98,8,13,7,10]))"
python3 -c "from pathlib import Path; Path('long.txt').write_text('x'*90 + '\n')"
sed -n 'l' control.txt
sed -n 'l' long.txt
printf 'a\nb\n' | sed -n '1{;=;p;};2{p;}'
printf '(a)\n' | sed -r 's/(a)/b/'
''');
      },
    );
  });
}

bool _bashSupports(String source) {
  if (!File('/bin/bash').existsSync()) {
    return false;
  }

  final ProcessResult result = Process.runSync('/bin/bash', <String>[
    '--noprofile',
    '--norc',
    '-c',
    source,
  ], runInShell: false);
  return result.exitCode == 0;
}

Future<void> _assertDashMatchesBash(String source) async {
  await _withTempDir((Directory tempDir) async {
    final Map<String, String> variables = <String, String>{
      'HOME': tempDir.path,
      'PATH': Platform.environment['PATH'] ?? '',
    };
    final _ShellRun dashResult = await _runDash(
      source,
      workingDirectory: tempDir,
      variables: variables,
    );
    final _ShellRun bashResult = await _runBash(
      source,
      workingDirectory: tempDir,
      environment: variables,
    );

    expect(dashResult.exitCode, bashResult.exitCode, reason: source);
    expect(dashResult.stdout, bashResult.stdout, reason: source);
    expect(dashResult.stderr, bashResult.stderr, reason: source);
  });
}

Future<_ShellRun> _runDash(
  String source, {
  required Directory workingDirectory,
  required Map<String, String> variables,
}) async {
  final DashShell shell = DashShell(
    environment: DashEnvironment(
      workingDirectory: workingDirectory,
      variables: variables,
    ),
  );
  try {
    final _BufferedSink stdoutSink = _BufferedSink();
    final _BufferedSink stderrSink = _BufferedSink();
    final DashExecutionResult result = await shell.execute(
      source,
      stdout: stdoutSink.sink,
      stderr: stderrSink.sink,
    );
    return _ShellRun(
      exitCode: result.exitCode,
      stdout: await stdoutSink.closeAndRead(),
      stderr: await stderrSink.closeAndRead(),
    );
  } finally {
    await shell.close();
  }
}

Future<_ShellRun> _runBash(
  String source, {
  required Directory workingDirectory,
  required Map<String, String> environment,
}) async {
  final ProcessResult result = await Process.run(
    '/bin/bash',
    <String>['--noprofile', '--norc', '-c', source],
    workingDirectory: workingDirectory.path,
    environment: <String, String>{...Platform.environment, ...environment},
    runInShell: false,
  );
  return _ShellRun(
    exitCode: result.exitCode,
    stdout: result.stdout.toString(),
    stderr: result.stderr.toString(),
  );
}

Future<void> _withTempDir(Future<void> Function(Directory tempDir) body) async {
  final Directory tempDir = await Directory.systemTemp.createTemp('dash-test-');
  try {
    await body(tempDir);
  } finally {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  }
}

final class _ShellRun {
  const _ShellRun({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
}

final class _BufferedSink {
  _BufferedSink() {
    final String path =
        '${Directory.systemTemp.path}/${DateTime.now().microsecondsSinceEpoch}-${_nextId++}.tmp';
    _file = File(path);
    _sink = _file.openWrite();
  }

  static int _nextId = 0;

  late final File _file;
  late final IOSink _sink;

  IOSink get sink => _sink;

  Future<String> closeAndRead() async {
    await _sink.close();
    if (!await _file.exists()) {
      return '';
    }
    final String value = await _file.readAsString();
    await _file.delete();
    return value;
  }
}
