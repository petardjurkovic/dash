import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dash/dash.dart';
import 'package:test/test.dart';

void main() {
  group('basic execution', () {
    test(r'handles quotes, escapes, assignments, and $? expansion', () async {
      final DashExecutionResult result = await _runScript(r'''
NAME=world
echo "hello $NAME" 'and spaces' plain\ text
false
echo $?
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'hello world and spaces plain text\n1\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'does not expose leading assignments to the same command expansion',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''x=1 echo "$x"''',
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, '\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('lets later leading assignments see earlier ones', () async {
      final DashExecutionResult result = await _runScript(r'''x=1 y=$x env''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('x=1\n'));
      expect(result.stdoutText, contains('y=1\n'));
      expect(result.stderrText, isEmpty);
    });

    test('supports nested command substitution', () async {
      final DashExecutionResult result = await _runScript(
        r'''echo "$(echo $(echo inner))"''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'inner\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'uses command substitution exit status for assignment-only commands',
      () async {
        final DashExecutionResult result = await _runScript(r'''x=$(false)''');

        expect(result.exitCode, 1);
        expect(result.stdoutText, isEmpty);
        expect(result.stderrText, isEmpty);
      },
    );
  });

  group('parameter expansion and field splitting', () {
    test('supports default-value parameter expansion variants', () async {
      final DashExecutionResult result = await _runScript(r'''
EMPTY=
echo "<${DASH_TEST_UNSET_A:-fallback}>"
echo "<${EMPTY:-fallback}>"
echo "<${EMPTY-fallback}>"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<fallback>\n<fallback>\n<>\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports assignment and alternate parameter expansion operators',
      () async {
        final DashExecutionResult result = await _runScript(r'''
echo "<${DASH_TEST_ASSIGN_A:=value}>"
echo "<$DASH_TEST_ASSIGN_A>"
SET_VALUE=hello
EMPTY=
echo "<${SET_VALUE:+alt}>"
echo "<${EMPTY:+alt}>"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<value>\n<value>\n<alt>\n<>\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'assigns := into temporary command bindings when appropriate',
      () async {
        final DashExecutionResult result = await _runScript(r'''
TMP= y=${TMP:=local} env
echo "<$TMP>"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, contains('TMP=local\n'));
        expect(result.stdoutText, contains('y=local\n'));
        expect(result.stdoutText, contains('<>\n'));
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports length expansion for variables and positional parameters',
      () async {
        final DashExecutionResult result = await _runScript(r'''
VALUE=hello
echo "<${#VALUE}>"
measure() { echo "<${#1}> <${#@}>"; }
measure ab cd
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<5>\n<2> <2>\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports nested expansion words in parameter expansion operands',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''echo "<${DASH_TEST_NESTED_A:-$(echo hi there)}>"''',
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<hi there>\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'reports runtime errors for :? expansions on unset parameters',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''echo ${DASH_TEST_REQUIRED_A:?required}''',
        );

        expect(result.exitCode, 1);
        expect(result.shouldExit, isTrue);
        expect(result.stdoutText, isEmpty);
        expect(
          result.stderrText,
          contains('dash: DASH_TEST_REQUIRED_A: required'),
        );
      },
    );

    test(
      'supports substring and pattern-removal parameter expansion operators',
      () async {
        final DashExecutionResult result = await _runScript(r'''
VALUE=abcdef
echo "<${VALUE:1:3}>"
echo "<${VALUE#*b}>"
echo "<${VALUE##*b}>"
echo "<${VALUE%c*}>"
echo "<${VALUE%%c*}>"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<bcd>\n<cdef>\n<cdef>\n<ab>\n<ab>\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports indirect, replacement, and case-conversion parameter expansion operators',
      () async {
        final DashExecutionResult result = await _runScript(r'''
TARGET=VALUE
VALUE='alpha beta alpha'
LIST=(alpha beta)
show() { for x; do echo "<$x>"; done; }
echo "<${!TARGET}>"
echo "<${VALUE/alpha/omega}>"
echo "<${VALUE//alpha/omega}>"
echo "<${VALUE/#alpha/omega}>"
echo "<${VALUE/%alpha/omega}>"
echo "<${VALUE^}>"
echo "<${VALUE^^}>"
echo "<${VALUE,}>"
echo "<${VALUE,,}>"
show "${LIST[@]/a*/z}"
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '<alpha beta alpha>\n'
          '<omega beta alpha>\n'
          '<omega beta omega>\n'
          '<omega beta alpha>\n'
          '<alpha beta omega>\n'
          '<Alpha beta alpha>\n'
          '<ALPHA BETA ALPHA>\n'
          '<alpha beta alpha>\n'
          '<alpha beta alpha>\n'
          '<z>\n'
          '<betz>\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test('supports ANSI-C and locale-specific quoting', () async {
      final DashExecutionResult result = await _runScript(r'''
VALUE=world
printf '<%s>\n' $'line1\nline2\t\x41'
printf '<%s>\n' $"hello $VALUE"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<line1\nline2\tA>\n<hello world>\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'preserves invalid ANSI-C escapes and decodes extended forms',
      () async {
        final DashExecutionResult result = await _runScript(r'''
printf '<%s>\n' $'\101\x41\u0042\U0001F600\cA\q\xZ'
VALUE='\101\x41\u0042\U0001F600\cA\q\xZ'
printf '<%s>\n' "${VALUE@E}"
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '<AAB\u{1F600}\u0001\\q\\xZ>\n<AAB\u{1F600}\u0001\\q\\xZ>\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test(r'supports gettext-backed locale translation for $"..."', () async {
      if (!await _commandExists('gettext') || !await _commandExists('msgfmt')) {
        return;
      }

      await _withTempDir((Directory tempDir) async {
        await _compileGettextCatalog(
          tempDir,
          locale: 'fr_FR.UTF-8',
          domain: 'dash',
          source: 'Hello \$USER',
          translation: 'Bonjour \$USER',
        );

        final DashExecutionResult result = await _runScript(
          r'''
USER=Petar
printf '<%s>\n' $"Hello $USER"
LC_ALL=C
printf '<%s>\n' $"Hello $USER"
''',
          variables: <String, String>{
            'TEXTDOMAIN': 'dash',
            'TEXTDOMAINDIR': tempDir.path,
            'LC_ALL': 'fr_FR.UTF-8',
          },
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<Bonjour Petar>\n<Hello Petar>\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test(r'respects shopt noexpand_translation for $"..."', () async {
      final DashExecutionResult result = await _runScript(r'''
VALUE=world
printf '<%s>\n' $"hello $VALUE"
shopt -s noexpand_translation
printf '<%s>\n' $"hello $VALUE"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<hello world>\n<hello \$VALUE>\n');
      expect(result.stderrText, isEmpty);
    });

    test(r'supports ${parameter@operator} transforms', () async {
      final DashExecutionResult result = await _runScript(r'''
VALUE='hello world'
ESCAPED='line\nbreak'
export VALUE
declare -a ARR=("two words" three)
printf '<%s>\n' "${VALUE@Q}"
printf '<%s>\n' "${ESCAPED@E}"
printf '<%s>\n' "${VALUE@U}"
printf '<%s>\n' "${VALUE@u}"
printf '<%s>\n' "${VALUE@L}"
printf '<%s>\n' "${VALUE@A}"
printf '<%s>\n' "${VALUE@a}"
for item in "${ARR[@]@Q}"; do printf '<%s>\n' "$item"; done
''');

      expect(result.exitCode, 0);
      expect(
        result.stdoutText,
        "<'hello world'>\n"
        '<line\n'
        'break>\n'
        '<HELLO WORLD>\n'
        '<Hello world>\n'
        '<hello world>\n'
        "<declare -x -- VALUE='hello world'>\n"
        '<x>\n'
        "<'two words'>\n"
        '<three>\n',
      );
      expect(result.stderrText, isEmpty);
    });

    test(r'supports fuller ${parameter@operator} coverage', () async {
      final DashExecutionResult result = await _runScript(r'''
foo_one=1
foo_two=2
declare -n REF=foo_one
declare -a ARR=("two words" three)
show() { for x; do printf '<%s>\n' "$x"; done; }
printf '<%s>\n' "${!foo_*}"
show "${!foo_@}"
printf '<%s>\n' "${!REF}"
printf '<%s>\n' "${ARR@K}"
show "${ARR@k}"
''');

      expect(result.exitCode, 0);
      expect(
        result.stdoutText,
        '<foo_one foo_two>\n'
        '<foo_one>\n'
        '<foo_two>\n'
        '<foo_one>\n'
        "<[0]='two words' [1]=three>\n"
        '<0>\n'
        '<two words>\n'
        '<1>\n'
        '<three>\n',
      );
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports tilde expansion for home and shell directory markers',
      () async {
        await _withTempDir((Directory tempDir) async {
          final Directory previous = Directory('${tempDir.path}/prev')
            ..createSync();
          final DashExecutionResult result = await _runScript(r'''
show() { for x; do echo "<$x>"; done; }
OLDPWD=$PWD
cd prev
show ~ ~/child ~+ ~-
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            '<${tempDir.path}>\n'
            '<${tempDir.path}/child>\n'
            '<${previous.path}>\n'
            '<${tempDir.path}>\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('supports brace expansion for literal lists and sequences', () async {
      final DashExecutionResult result = await _runScript(r'''
SUFFIX=tail
show() { for x; do echo "<$x>"; done; }
show pre{a,b}$SUFFIX {3..1} x{07..09}y
set +B
show {left,right}
''');

      expect(result.exitCode, 0);
      expect(
        result.stdoutText,
        '<preatail>\n'
        '<prebtail>\n'
        '<3>\n'
        '<2>\n'
        '<1>\n'
        '<x07y>\n'
        '<x08y>\n'
        '<x09y>\n'
        '<{left,right}>\n',
      );
      expect(result.stderrText, isEmpty);
    });

    test('performs field splitting on unquoted expansion results', () async {
      final DashExecutionResult result = await _runScript(r'''
LIST="alpha beta"
count() { echo $#; for x; do echo "<$x>"; done; }
count $LIST
count "$LIST"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '2\n<alpha>\n<beta>\n1\n<alpha beta>\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'drops empty unquoted fields and preserves empty fields with non-whitespace IFS',
      () async {
        final DashExecutionResult result = await _runScript(r'''
EMPTY=
LIST="a::b"
count() { echo $#; for x; do echo "<$x>"; done; }
count $EMPTY
IFS=:
count $LIST
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '0\n3\n<a>\n<>\n<b>\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('applies globbing after field splitting', () async {
      await _withTempDir((Directory tempDir) async {
        File('${tempDir.path}/a.dart').writeAsStringSync('a');
        File('${tempDir.path}/b.txt').writeAsStringSync('b');

        final DashExecutionResult result = await _runScript(r'''
PATTERNS="*.dart *.txt"
count() { echo $#; for x; do echo "<$x>"; done; }
count $PATTERNS
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, '2\n<a.dart>\n<b.txt>\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test('supports indexed array expansion for values and keys', () async {
      final DashExecutionResult result = await _runScript(r'''
declare -a arr
arr[0]='alpha beta'
arr[1]=
arr[2]=gamma
count() { echo $#; for x; do echo "<$x>"; done; }
count "${arr[@]}"
count ${arr[@]}
IFS=:
echo "<${arr[*]}>"
count "${!arr[@]}"
declare -p arr
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('3\n<alpha beta>\n<>\n<gamma>\n'));
      expect(result.stdoutText, contains('3\n<alpha>\n<beta>\n<gamma>\n'));
      expect(result.stdoutText, contains('<alpha beta::gamma>\n'));
      expect(result.stdoutText, contains('3\n<0>\n<1>\n<2>\n'));
      expect(
        result.stdoutText,
        contains("declare -a arr=([0]='alpha beta' [1]='' [2]=gamma)\n"),
      );
      expect(result.stderrText, isEmpty);
    });

    test('supports indexed and associative array literals', () async {
      final DashExecutionResult result = await _runScript(r'''
arr=(alpha "beta gamma" "" delta)
count() { echo $#; for x; do echo "<$x>"; done; }
count "${arr[@]}"
count ${arr[@]}
colors=([apple]=red [banana]="light yellow")
echo "<${colors[apple]}:${colors[banana]}>"
count "${!colors[@]}"
declare -p arr
declare -p colors
''');

      expect(result.exitCode, 0);
      expect(
        result.stdoutText,
        contains('4\n<alpha>\n<beta gamma>\n<>\n<delta>\n'),
      );
      expect(
        result.stdoutText,
        contains('4\n<alpha>\n<beta>\n<gamma>\n<delta>\n'),
      );
      expect(result.stdoutText, contains('<red:light yellow>\n'));
      expect(result.stdoutText, contains('2\n<apple>\n<banana>\n'));
      expect(
        result.stdoutText,
        contains(
          "declare -a arr=([0]=alpha [1]='beta gamma' [2]='' [3]=delta)\n",
        ),
      );
      expect(
        result.stdoutText,
        contains("declare -A colors=([apple]=red [banana]='light yellow')\n"),
      );
      expect(result.stderrText, isEmpty);
    });

    test('keeps associative array iteration in insertion order', () async {
      final DashExecutionResult result = await _runScript(r'''
declare -A map=([right]=blue [left]=red)
map[center]=green
printf '<%s>\n' "${!map[@]}"
declare -p map
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('<right>\n<left>\n<center>\n'));
      expect(
        result.stdoutText,
        contains("declare -A map=([right]=blue [left]=red [center]=green)\n"),
      );
      expect(result.stderrText, isEmpty);
    });

    test('supports dynamic subscripts and append semantics', () async {
      final DashExecutionResult result = await _runScript(r'''
i=1
key=apple
arr=(zero one)
arr[$i]=ONE
arr+=(two "three four")
arr[1]+=X
declare -A map
map[$key]=red
map+=([banana]="light yellow")
echo "<${arr[$i]}:${arr[-1]}:${map[$key]}:${map[banana]}>"
declare -p arr
declare -p map
''');

      expect(result.exitCode, 0);
      expect(
        result.stdoutText,
        contains('<ONEX:three four:red:light yellow>\n'),
      );
      expect(
        result.stdoutText,
        contains(
          "declare -a arr=([0]=zero [1]=ONEX [2]=two [3]='three four')\n",
        ),
      );
      expect(
        result.stdoutText,
        contains("declare -A map=([apple]=red [banana]='light yellow')\n"),
      );
      expect(result.stderrText, isEmpty);
    });

    test(
      'treats bare array names like element zero and normalizes negatives',
      () async {
        final DashExecutionResult result = await _runScript(r'''
arr=(zero one two)
declare -A map=([apple]=red)
echo "<${arr}>:${arr[-1]}:${arr[-2]}>"
echo "<${map:-missing}>"
map[0]=root
echo "<${map:-missing}>"
unset arr[-1]
echo "<${#arr[@]}:${arr[-1]}>"
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '<zero>:two:one>\n<missing>\n<root>\n<2:one>\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test('supports compound array arguments to declare', () async {
      final DashExecutionResult result = await _runScript(r'''
declare values=(one "two words" "")
declare -A colors=([apple]=red [banana]="light yellow")
echo "<${values[1]}:${values[2]}>"
echo "<${colors[apple]}:${colors[banana]}>"
declare -p values
declare -p colors
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('<two words:>\n'));
      expect(result.stdoutText, contains('<red:light yellow>\n'));
      expect(
        result.stdoutText,
        contains("declare -a values=([0]=one [1]='two words' [2]='')\n"),
      );
      expect(
        result.stdoutText,
        contains("declare -A colors=([apple]=red [banana]='light yellow')\n"),
      );
      expect(result.stderrText, isEmpty);
    });

    test('supports compound array append arguments to declare', () async {
      final DashExecutionResult result = await _runScript(r'''
declare values=(one "two words")
declare values+=(three)
declare -A colors=([apple]=red)
declare colors+=([banana]="light yellow")
echo "<${values[-1]}:${colors[banana]}>"
declare -p values
declare -p colors
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('<three:light yellow>\n'));
      expect(
        result.stdoutText,
        contains("declare -a values=([0]=one [1]='two words' [2]=three)\n"),
      );
      expect(
        result.stdoutText,
        contains("declare -A colors=([apple]=red [banana]='light yellow')\n"),
      );
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports arithmetic subscripts in declare, local, and unset',
      () async {
        final DashExecutionResult result = await _runScript(r'''
declare arr=(zero one two)
declare arr[1+2]=three
f() {
  local local_arr
  local_arr[1+1]=ok
  echo "<${local_arr[2]}>"
}
f
unset "arr[1+1]"
echo "<${#arr[@]}:${arr[3]}:${arr[2]-missing}>"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<ok>\n<3:three:missing>\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('rejects implicit entries in associative array literals', () async {
      final DashExecutionResult result = await _runScript(r'''
declare -A colors=([apple]=red banana)
''');

      expect(result.exitCode, 1);
      expect(result.stdoutText, isEmpty);
      expect(
        result.stderrText,
        contains(
          'Associative array literals require explicit [key]=value entries',
        ),
      );
    });

    test(
      'supports array slicing and element-wise pattern removal in parameter expansion',
      () async {
        final DashExecutionResult result = await _runScript(r'''
declare items=(one omega three)
count() { echo $#; for x; do echo "<$x>"; done; }
count "${items[@]:1:2}"
count "${items[@]#o}"
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '2\n<omega>\n<three>\n3\n<ne>\n<mega>\n<three>\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports mixed-word array expansions with prefix and suffix text',
      () async {
        final DashExecutionResult result = await _runScript(r'''
arr=(a "b c" "")
show() { for value; do echo "<$value>"; done; }
show "x${arr[@]}y"
echo ---
show x${arr[@]}y
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '<xa>\n<b c>\n<y>\n---\n<xa>\n<b>\n<c>\n<y>\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test('treats unset arr[@] and arr[*] as whole-array unsets', () async {
      final DashExecutionResult result = await _runScript(r'''
arr=(one two)
unset "arr[@]"
echo "<${#arr[@]}:${arr[0]-missing}>"
arr=(left right)
unset "arr[*]"
echo "<${#arr[@]}:${arr[0]-missing}>"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<0:missing>\n<0:missing>\n');
      expect(result.stderrText, isEmpty);
    });

    test('reports scalar element unsets as array misuse', () async {
      final DashExecutionResult result = await _runScript(r'''
value=hello
unset "value[0]"
''');

      expect(result.exitCode, 1);
      expect(result.stdoutText, isEmpty);
      expect(result.stderrText, contains('value: not an array variable'));
    });
  });

  group('extended test and arithmetic', () {
    test(
      'supports [[ ]] conditionals with pattern and regex operators',
      () async {
        final DashExecutionResult result = await _runScript(r'''
VALUE=foobar
if [[ $VALUE == foo* && 3 -lt 4 ]]; then echo pattern; fi
if [[ $VALUE =~ '^foo.*bar$' ]]; then echo regex; fi
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'pattern\nregex\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      r'supports (( )) statements and $(( )) expansion with assignment',
      () async {
        final DashExecutionResult result = await _runScript(r'''
i=1
(( i += 2 ))
echo "<$i>"
echo "<$((i * 3 + 1))>"
echo "<$((++i))> <$i>"
echo "<$((i++))> <$i>"
(( i - 5 ))
echo "<$?>"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<3>\n<10>\n<4> <4>\n<4> <5>\n<1>\n');
        expect(result.stderrText, isEmpty);
      },
    );
  });

  group('redirections and pipelines', () {
    test('supports output, append, and input redirections', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
echo first > out.txt
echo second >> out.txt
cat < out.txt
''', workingDirectory: tempDir);

        final File outputFile = File('${tempDir.path}/out.txt');
        expect(result.exitCode, 0);
        expect(result.stdoutText, 'first\nsecond\n');
        expect(result.stderrText, isEmpty);
        expect(outputFile.readAsStringSync(), 'first\nsecond\n');
      });
    });

    test(
      'supports fd duplication and closing for shell output streams',
      () async {
        final DashExecutionResult result = await _runScript(r'''
echo redirected >&2
echo hidden >&-
break 2>&-
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, isEmpty);
        expect(result.stderrText, 'redirected\n');
      },
    );

    test('supports closing inherited stdin with <&-', () async {
      final DashExecutionResult result = await _runScript(r'''
echo hello | cat <&-
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, isEmpty);
      expect(result.stderrText, isEmpty);
    });

    test('supports >| to override noclobber', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
echo old > out.txt
set -o noclobber
echo new >| out.txt
cat out.txt
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'new\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test('supports command substitution in redirection targets', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
echo hi > $(echo out.txt)
cat out.txt
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'hi\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test('supports input and output process substitution', () async {
      final DashExecutionResult result = await _runScript(r'''
cat <(printf 'alpha\n')
cat < <(printf 'beta\n')
printf 'mixed\n' > >(tr a-z A-Z)
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'alpha\nbeta\nMIXED\n');
      expect(result.stderrText, isEmpty);
    });

    test('streams process substitution producers concurrently', () async {
      final DashExecutionResult result = await _runScript(
        r'''head -n 1 <(yes | cat)''',
      ).timeout(const Duration(seconds: 2));

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'y\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports stderr redirection and append for builtin commands', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
break 2> err.txt
break 2>> err.txt
cat err.txt
''', workingDirectory: tempDir);

        const String warning =
            "dash: break: only meaningful in a 'for', 'while', or 'until' loop\n";
        final File errorFile = File('${tempDir.path}/err.txt');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '$warning$warning');
        expect(result.stderrText, isEmpty);
        expect(errorFile.readAsStringSync(), '$warning$warning');
      });
    });

    test(
      'duplicates stderr into redirected stdout when 2>&1 follows >',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
sh -c "printf 'out\n'; printf 'err\n' >&2" > both.txt 2>&1
cat both.txt
''', workingDirectory: tempDir);

          final File outputFile = File('${tempDir.path}/both.txt');
          expect(result.exitCode, 0);
          expect(result.stdoutText, 'out\nerr\n');
          expect(result.stderrText, isEmpty);
          expect(outputFile.readAsStringSync(), 'out\nerr\n');
        });
      },
    );

    test('keeps stderr on shell stdout when 2>&1 precedes >', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
sh -c "printf 'out\n'; printf 'err\n' >&2" 2>&1 > out.txt
cat out.txt
''', workingDirectory: tempDir);

        final File outputFile = File('${tempDir.path}/out.txt');
        expect(result.exitCode, 0);
        expect(result.stdoutText, 'err\nout\n');
        expect(result.stderrText, isEmpty);
        expect(outputFile.readAsStringSync(), 'out\n');
      });
    });

    test('preserves merged output order through function execution', () async {
      final DashExecutionResult result = await _runScript(r'''
f() { break; echo after; }
f 2>&1
''');

      expect(result.exitCode, 0);
      expect(
        result.stdoutText,
        "dash: break: only meaningful in a 'for', 'while', or 'until' loop\n"
        'after\n',
      );
      expect(result.stderrText, isEmpty);
    });

    test('expands heredoc bodies without stripping literal quotes', () async {
      final DashExecutionResult result = await _runScript(r'''
NAME=world
cat <<EOF
\$NAME "$NAME" $(echo hi)
EOF
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '\$NAME "world" hi\n');
      expect(result.stderrText, isEmpty);
    });

    test('suppresses expansion for quoted heredoc delimiters', () async {
      final DashExecutionResult result = await _runScript(r'''
NAME=world
cat <<'EOF'
"$NAME" $(echo hi)
EOF
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '"\$NAME" \$(echo hi)\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports here strings and temporary assignments in redirections',
      () async {
        final DashExecutionResult result = await _runScript(r'''
VALUE=here cat <<EOF
<$VALUE>
EOF
VALUE=there cat <<< "$VALUE"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<here>\nthere\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('supports <<- tab-stripping heredocs', () async {
      final DashExecutionResult result = await _runScript('''
cat <<-EOF
\tone
\t\ttwo
EOF
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'one\ntwo\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports redirection-only commands', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
> empty.txt
echo done
''', workingDirectory: tempDir);

        final File emptyFile = File('${tempDir.path}/empty.txt');
        expect(result.exitCode, 0);
        expect(result.stdoutText, 'done\n');
        expect(result.stderrText, isEmpty);
        expect(emptyFile.existsSync(), isTrue);
        expect(emptyFile.readAsBytesSync(), isEmpty);
      });
    });

    test(
      'supports general fd duplication chains beyond stdout and stderr',
      () async {
        final DashExecutionResult result = await _runScript(r'''
sh -c "printf 'out\n'; printf 'err\n' >&2" 3>&1 1>&2 2>&3
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'err\n');
        expect(result.stderrText, 'out\n');
      },
    );

    test('supports using extra input descriptors within a command', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
echo payload > in.txt
cat 3< in.txt 0<&3
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'payload\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test(
      'lets builtins and external children use command-scoped extra descriptors',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'alpha beta\n' > input.txt
read -u 3 value 3< input.txt
echo "<$value>"
sh -c 'cat <&3' 3< input.txt
sh -c 'printf "omega\n" >&4' 4>> output.txt
cat output.txt
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, '<alpha beta>\nalpha beta\nomega\n');
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('supports &> to redirect stdout and stderr together', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
sh -c "printf 'out\n'; printf 'err\n' >&2" &> both.txt
cat both.txt
''', workingDirectory: tempDir);

        final File outputFile = File('${tempDir.path}/both.txt');
        expect(result.exitCode, 0);
        expect(result.stdoutText, 'out\nerr\n');
        expect(result.stderrText, isEmpty);
        expect(outputFile.readAsStringSync(), 'out\nerr\n');
      });
    });

    test('supports &>> to append stdout and stderr together', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
sh -c "printf 'out1\n'; printf 'err1\n' >&2" &>> both.txt
sh -c "printf 'out2\n'; printf 'err2\n' >&2" &>> both.txt
cat both.txt
''', workingDirectory: tempDir);

        final File outputFile = File('${tempDir.path}/both.txt');
        expect(result.exitCode, 0);
        expect(result.stdoutText, 'out1\nerr1\nout2\nerr2\n');
        expect(result.stderrText, isEmpty);
        expect(outputFile.readAsStringSync(), 'out1\nerr1\nout2\nerr2\n');
      });
    });

    test('supports allocated output descriptors across commands', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
{fd}> out.txt
echo shell
echo first >&$fd
echo second >&$fd
cat out.txt
''', workingDirectory: tempDir);

        final File outputFile = File('${tempDir.path}/out.txt');
        expect(result.exitCode, 0);
        expect(result.stdoutText, 'shell\nfirst\nsecond\n');
        expect(result.stderrText, isEmpty);
        expect(outputFile.readAsStringSync(), 'first\nsecond\n');
      });
    });

    test('supports allocated read-write descriptors opened with <>', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
echo first > data.txt
{fd}<> data.txt
cat <&$fd
echo second >&$fd
cat <&$fd
cat data.txt
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'first\nfirst\nsecond\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test(
      'materializes readable inherited descriptors from the current shell view for external children',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'first\nsecond\n' > data.txt
{fd}<> data.txt
read -u $fd line
echo "<$line>"
sh -c "cat <&$fd"
cat <&$fd
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, '<first>\nsecond\n');
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'reconciles external child writes back into read-write inherited descriptors',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'first\nsecond\n' > data.txt
{fd}<> data.txt
read -u $fd line
echo "<$line>"
sh -c "printf 'THIRD\n' >&$fd"
cat <&$fd
cat data.txt
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, '<first>\n\nfirst\nTHIRD\n\n');
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'reconciles append-mode inherited descriptors after external child writes',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'base\n' > out.txt
{fd}>> out.txt
sh -c "printf 'child\n' >&$fd"
echo shell >&$fd
cat out.txt
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, 'base\nchild\nshell\n');
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('supports closing allocated descriptors with {name}>&-', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
{fd}> out.txt
echo before >&$fd
{fd}>&-
echo after >&$fd
status=$?
cat out.txt
echo $status
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'before\n1\n');
        expect(result.stderrText, 'dash: bad file descriptor: 10\n');
      });
    });

    test('supports ordinary pipelines', () async {
      final DashExecutionResult result = await _runScript(
        r'''echo hello | tr a-z A-Z''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'HELLO\n');
      expect(result.stderrText, isEmpty);
    });

    test('streams external-command pipelines', () async {
      final DashExecutionResult result = await _runScript(
        r'''yes | head -n 3''',
      );

      expect(result.exitCode, 0);
      expect(_nonEmptyLines(result.stdoutText), <String>['y', 'y', 'y']);
      expect(result.stderrText, anyOf(isEmpty, contains('Broken pipe')));
    });

    test(
      'lets external children inherit extra readable pipeline descriptors',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''printf 'hello\n' | sh -c 'cat <&3' 3<&0''',
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'hello\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'lets external children inherit extra writable pipeline descriptors',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''sh -c "printf 'hello\n' >&3" 3>&1 | cat''',
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'hello\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('supports grouped commands as pipeline stages', () async {
      final DashExecutionResult result = await _runScript(
        r'''printf 'value\n' | { read line; echo "<$line>"; }''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<value>\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports subshells as pipeline stages', () async {
      final DashExecutionResult result = await _runScript(
        r'''printf 'value\n' | (read line; echo "<$line>")''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<value>\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'streams function pipeline stages without buffering the whole input',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''capture() { read line; echo "$line"; }; yes | capture''',
        ).timeout(const Duration(seconds: 2));

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'y\n');
        expect(result.stderrText, anyOf(isEmpty, contains('Broken pipe')));
      },
    );

    test(
      'streams grouped pipeline stages without buffering the whole input',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''yes | { read line; echo "$line"; }''',
        ).timeout(const Duration(seconds: 2));

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'y\n');
        expect(result.stderrText, anyOf(isEmpty, contains('Broken pipe')));
      },
    );

    test(
      'supports non-external producers feeding external consumers in concurrent pipelines',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''produce() { printf 'alpha\nbeta\n'; }; produce | head -n 1''',
        ).timeout(const Duration(seconds: 2));

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'alpha\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'does not leak builtin pipeline state into the parent shell',
      () async {
        final DashExecutionResult result = await _runScript(r'''
value=before
printf 'after\n' | read value
echo "<$value>"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, '<before>\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'does not leak function pipeline state into the parent shell',
      () async {
        final DashExecutionResult result = await _runScript(r'''
set_value() {
  value=after
  echo payload
}
value=before
set_value | cat
echo "<$value>"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'payload\n<before>\n');
        expect(result.stderrText, isEmpty);
      },
    );
  });

  group('control flow', () {
    test('supports if, elif, and else branches', () async {
      final DashExecutionResult result = await _runScript(r'''
if false; then
  echo no
elif true; then
  echo yes
else
  echo maybe
fi
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'yes\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports while loops', () async {
      final DashExecutionResult result = await _runScript(
        r'''i=0; while [ $i -lt 3 ]; do echo $i; i=$(expr $i + 1); done''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, '0\n1\n2\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports until loops', () async {
      final DashExecutionResult result = await _runScript(
        r'''i=0; until [ $i -ge 3 ]; do echo $i; i=$(expr $i + 1); done''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, '0\n1\n2\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports for loops over explicit lists', () async {
      final DashExecutionResult result = await _runScript(
        r'''for x in a b c; do echo $x; done''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'a\nb\nc\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports arithmetic for loops', () async {
      final DashExecutionResult result = await _runScript(r'''
sum=0
for ((i = 0; i < 4; i++)); do
  sum=$((sum + i))
done
echo $sum
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '6\n');
      expect(result.stderrText, isEmpty);
    });

    test('runs arithmetic for updates after continue', () async {
      final DashExecutionResult result = await _runScript(r'''
for ((i = 0; i < 4; i++)); do
  if (( i == 1 )); then
    continue
  fi
  echo $i
done
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '0\n2\n3\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports select loops with piped input', () async {
      final DashExecutionResult result = await _runScript(r'''
printf '2\n' | select choice in alpha beta gamma; do
  echo "<$choice:$REPLY>"
  break
done
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<beta:2>\n');
      expect(result.stderrText, contains('1) alpha'));
      expect(result.stderrText, contains('#? '));
    });

    test('supports case with alternation', () async {
      final DashExecutionResult result = await _runScript(
        r'''case parser.dart in *.txt|*.md) echo no ;; *.dart) echo yes ;; esac''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'yes\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports case fallthrough terminators ;& and ;;&', () async {
      final DashExecutionResult result = await _runScript(r'''
case dart in
  d*) echo one ;&
  z*) echo two ;;&
  da*) echo three ;;
esac
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'one\ntwo\nthree\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports break with loop levels', () async {
      final DashExecutionResult result = await _runScript(
        r'''for x in a b; do for y in c d; do echo $x$y; break 2; done; done; echo done''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'ac\ndone\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports continue with loop levels', () async {
      final DashExecutionResult result = await _runScript(
        r'''i=0; while [ $i -lt 2 ]; do i=$(expr $i + 1); for x in a b; do echo $i$x; continue 2; done; echo never; done''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, '1a\n2a\n');
      expect(result.stderrText, isEmpty);
    });

    test('warns but succeeds when break is used outside a loop', () async {
      final DashExecutionResult result = await _runScript(r'''break''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, isEmpty);
      expect(
        result.stderrText,
        contains("only meaningful in a 'for', 'while', or 'until' loop"),
      );
    });
  });

  group('logical operators and grouping', () {
    test('supports && short-circuiting', () async {
      final DashExecutionResult result = await _runScript(
        r'''false && echo no; true && echo yes''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'yes\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports || short-circuiting and left-associative and-or lists',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''false || true && echo yes''',
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'yes\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('supports ! negation', () async {
      final DashExecutionResult result = await _runScript(
        r'''! false; echo $?''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, '0\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports grouped commands in the current shell', () async {
      final DashExecutionResult result = await _runScript(
        r'''{ x=1; echo "inside=<$x>"; }; echo "after=<$x>"''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'inside=<1>\nafter=<1>\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports grouped commands in and-or lists', () async {
      final DashExecutionResult result = await _runScript(
        r'''{ false; } || echo fallback''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'fallback\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports subshells with isolated state', () async {
      await _withTempDir((Directory tempDir) async {
        final Directory child = Directory('${tempDir.path}/child')
          ..createSync();

        final DashExecutionResult result = await _runScript(r'''
(x=1; cd child; echo "inside=<$x:$PWD>"; exit 7)
echo $?
echo "after=<$x:$PWD>"
pwd
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          'inside=<1:${child.path}>\n'
          '7\n'
          'after=<:${tempDir.path}>\n'
          '${tempDir.path}\n',
        );
        expect(result.stderrText, isEmpty);
      });
    });

    test('does not leak function definitions from a subshell', () async {
      final DashExecutionResult result = await _runScript(
        r'''(f() { echo hi; }); f''',
      );

      expect(result.exitCode, 127);
      expect(result.stdoutText, isEmpty);
      expect(result.stderrText, contains('command not found'));
    });
  });

  group('functions and shell state', () {
    test(
      'supports name-parentheses function definitions with positional parameters',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''show() { echo "$1 $2 $#"; }; show alpha beta''',
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'alpha beta 2\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('supports function-keyword definitions', () async {
      final DashExecutionResult result = await _runScript(
        r'''function greet { echo "hi $1"; }; greet dart''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'hi dart\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports for loops over function positional parameters', () async {
      final DashExecutionResult result = await _runScript(
        r'''show() { for x; do echo $x; done; }; show a b''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'a\nb\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'restores only temporary assignment variables around function calls',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''f() { echo "inside=<$x>"; x=2; y=3; }; x=1 f; echo "after-x=<$x> after-y=<$y>"''',
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'inside=<1>\nafter-x=<> after-y=<3>\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'preserves physical cwd changes while restoring temporary PWD values',
      () async {
        await _withTempDir((Directory tempDir) async {
          final Directory target = Directory('${tempDir.path}/target')
            ..createSync();

          final DashExecutionResult result = await _runScript(r'''
f() { cd target; echo "inside=<$PWD> old=<$OLDPWD>"; }
PWD=/fake f
echo "after=<$PWD> old=<$OLDPWD>"
pwd
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'inside=<${target.path}> old=</fake>\n'
            'after=<${tempDir.path}> old=</fake>\n'
            '${target.path}\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('supports compound array arguments to local', () async {
      final DashExecutionResult result = await _runScript(r'''
arr=global
f() {
  local arr=(one "two words")
  local -A map=([left]=red [right]="blue green")
  echo "<${arr[0]}:${arr[1]}:${map[left]}:${map[right]}>"
}
f
echo "<$arr:${map[left]}>"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<one:two words:red:blue green>\n<global:>\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports compound array append arguments to local', () async {
      final DashExecutionResult result = await _runScript(r'''
f() {
  local arr=(one)
  local arr+=(two "three four")
  local -A map=([left]=red)
  local map+=([right]="blue green")
  declare -p arr
  declare -p map
}
f
''');

      expect(result.exitCode, 0);
      expect(
        result.stdoutText,
        contains("declare -a arr=([0]=one [1]=two [2]='three four')\n"),
      );
      expect(
        result.stdoutText,
        contains("declare -A map=([left]=red [right]='blue green')\n"),
      );
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports builtin element assignments for declare and local',
      () async {
        final DashExecutionResult result = await _runScript(r'''
scalar=base
declare scalar[1]=next
declare -A colors[apple]=red
f() {
  local scalar[2]='three four'
  local -A colors[banana]='light yellow'
  declare -p scalar
  declare -p colors
}
f
declare -p scalar
declare -p colors
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          contains("declare -a scalar=([0]=base [1]=next [2]='three four')\n"),
        );
        expect(
          result.stdoutText,
          contains("declare -A colors=([apple]=red [banana]='light yellow')\n"),
        );
        expect(
          result.stdoutText,
          contains("declare -a scalar=([0]=base [1]=next)\n"),
        );
        expect(
          result.stdoutText,
          contains("declare -A colors=([apple]=red)\n"),
        );
        expect(result.stderrText, isEmpty);
      },
    );
  });

  group('globbing', () {
    test(
      'expands unquoted globs in sorted order and skips hidden files',
      () async {
        await _withTempDir((Directory tempDir) async {
          File('${tempDir.path}/c.dart').writeAsStringSync('c');
          File('${tempDir.path}/a.dart').writeAsStringSync('a');
          File('${tempDir.path}/b.txt').writeAsStringSync('b');
          File('${tempDir.path}/.hidden.dart').writeAsStringSync('hidden');

          final DashExecutionResult result = await _runScript(
            r'''echo *.dart''',
            workingDirectory: tempDir,
          );

          expect(result.exitCode, 0);
          expect(result.stdoutText, 'a.dart c.dart\n');
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('does not expand quoted globs', () async {
      await _withTempDir((Directory tempDir) async {
        File('${tempDir.path}/a.dart').writeAsStringSync('a');

        final DashExecutionResult result = await _runScript(
          r'''echo "*.dart"''',
          workingDirectory: tempDir,
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, '*.dart\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test('leaves unmatched globs unchanged', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(
          r'''echo *.md''',
          workingDirectory: tempDir,
        );

        expect(result.exitCode, 0);
        expect(result.stdoutText, '*.md\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test('supports shopt nullglob', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
count() { echo $#; for x; do echo "<$x>"; done; }
count *.md
shopt -s nullglob
count *.md
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, '1\n<*.md>\n0\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test('supports shopt dotglob and nocaseglob', () async {
      await _withTempDir((Directory tempDir) async {
        File('${tempDir.path}/main.dart').writeAsStringSync('main');
        File('${tempDir.path}/.hidden.dart').writeAsStringSync('hidden');
        File('${tempDir.path}/alpha.txt').writeAsStringSync('alpha');
        File('${tempDir.path}/Upper.TXT').writeAsStringSync('upper');

        final DashExecutionResult result = await _runScript(r'''
count() { echo $#; for x; do echo "<$x>"; done; }
count *.dart
shopt -s dotglob
count *.dart
shopt -s nocaseglob
count *.txt
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '1\n<main.dart>\n'
          '2\n<.hidden.dart>\n<main.dart>\n'
          '2\n<Upper.TXT>\n<alpha.txt>\n',
        );
        expect(result.stderrText, isEmpty);
      });
    });

    test('supports shopt failglob', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(
          r'''shopt -s failglob; echo *.md''',
          workingDirectory: tempDir,
        );

        expect(result.exitCode, 1);
        expect(result.stderrText, contains('dash: no match: *.md'));
      });
    });
  });

  group('builtins and errors', () {
    test('supports pwd, cd, and updates OLDPWD', () async {
      await _withTempDir((Directory tempDir) async {
        final Directory subdir = Directory('${tempDir.path}/subdir')
          ..createSync();

        final DashExecutionResult result = await _runScript(r'''
pwd
cd subdir
echo "$OLDPWD"
pwd
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '${tempDir.path}\n${tempDir.path}\n${subdir.path}\n',
        );
        expect(result.stderrText, isEmpty);
      });
    });

    test('shows temporary variables in env output', () async {
      final DashExecutionResult result = await _runScript(
        r'''TEST_VAR=ok env''',
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('TEST_VAR=ok\n'));
      expect(result.stderrText, isEmpty);
    });

    test('returns command-not-found errors for missing executables', () async {
      final DashExecutionResult result = await _runScript(
        r'''definitely-not-a-real-command''',
      );

      expect(result.exitCode, 127);
      expect(result.stdoutText, isEmpty);
      expect(result.stderrText, contains('command not found'));
    });

    test(
      'returns shouldExit and stops later commands for exit builtin',
      () async {
        final DashExecutionResult result = await _runScript(
          r'''echo before; exit 7; echo after''',
        );

        expect(result.exitCode, 7);
        expect(result.shouldExit, isTrue);
        expect(result.stdoutText, 'before\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('throws syntax errors for unterminated quotes', () {
      expect(
        () => DashParser(r'''echo "unterminated''').parse(),
        throwsA(isA<DashSyntaxException>()),
      );
    });
  });

  group('shell builtins and script args', () {
    test('wires arg0 and positional parameters into shell execution', () async {
      final DashExecutionResult result = await _runScriptWithArgs(
        r'''echo "$0|$1|$2|$#|$@"''',
        arg0: 'script.sh',
        positionalParameters: <String>['one', 'two'],
      );

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'script.sh|one|two|2|one two\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'exports variables to child processes and unset clears them',
      () async {
        final DashExecutionResult result = await _runScript(r'''
PLAIN=1
sh -c 'printf "<%s>\n" "${PLAIN-unset}"'
export PLAIN
FOO=from-prefix export BAR=bar
sh -c 'printf "<%s:%s:%s>\n" "${PLAIN-unset}" "${FOO-unset}" "${BAR-unset}"'
echo "<$FOO>"
unset PLAIN FOO BAR
sh -c 'printf "<%s:%s:%s>\n" "${PLAIN-unset}" "${FOO-unset}" "${BAR-unset}"'
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '<unset>\n<1:unset:bar>\n<from-prefix>\n<unset:unset:unset>\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test('keeps local variables scoped to the active function', () async {
      final DashExecutionResult result = await _runScript(r'''
x=global
f() { local x=local y; echo "inside=<$x:${y+set}:$y>"; y=inner; }
f
echo "after=<$x:${y+set}:$y>"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'inside=<local:set:>\nafter=<global::>\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports return inside functions and errors outside them', () async {
      final DashExecutionResult result = await _runScript(r'''
f() { echo before; return 7; echo after; }
f
echo $?
return 1
''');

      expect(result.exitCode, 1);
      expect(result.stdoutText, 'before\n7\n');
      expect(
        result.stderrText,
        'dash: return: can only return from a function or sourced script\n',
      );
    });

    test('supports set and shift for positional parameters', () async {
      final DashExecutionResult result = await _runScript(r'''
set -- a b c
echo "<$1:$2:$#>"
shift
echo "<$1:$2:$#>"
set x y
echo "<$1:$2:$#>"
shift 2
echo "<$#>"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '<a:b:3>\n<b:c:2>\n<x:y:2>\n<0>\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports set option listings and toggles', () async {
      final DashExecutionResult result = await _runScript(r'''
set -o
set +o
set -afu
set -- left right
echo "<$1:$2:$#>"
set +fu
set -o
set +o
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('allexport        off\n'));
      expect(result.stdoutText, contains('braceexpand      on\n'));
      expect(result.stdoutText, contains('pipefail         off\n'));
      expect(result.stdoutText, contains('set -o braceexpand\n'));
      expect(result.stdoutText, contains('set -o hashall\n'));
      expect(result.stdoutText, contains('<left:right:2>\n'));
      expect(result.stdoutText, contains('allexport        on\n'));
      expect(result.stdoutText, contains('noglob           off\n'));
      expect(result.stdoutText, contains('nounset          off\n'));
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports shopt listings, queries, -o bridge, and sourcepath',
      () async {
        await _withTempDir((Directory tempDir) async {
          final Directory pathDir = Directory('${tempDir.path}/pathbin')
            ..createSync();
          File('${pathDir.path}/lib.sh').writeAsStringSync('echo sourced\n');

          final DashExecutionResult result = await _runScript(
            r'''
shopt -p nullglob sourcepath
shopt -s nullglob
shopt -q nullglob
echo "<nullglob:$?>"
shopt -s -o nounset
shopt -q -o nounset
echo "<nounset:$?>"
source lib.sh
shopt -u sourcepath
source lib.sh
echo "<source:$?>"
shopt -p -o nounset
''',
            workingDirectory: tempDir,
            variables: <String, String>{'PATH': pathDir.path},
          );

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            contains('shopt -u nullglob\nshopt -s sourcepath\n'),
          );
          expect(result.stdoutText, contains('<nullglob:0>\n'));
          expect(result.stdoutText, contains('<nounset:0>\n'));
          expect(result.stdoutText, contains('sourced\n'));
          expect(result.stdoutText, contains('<source:1>\n'));
          expect(result.stdoutText, contains('set -o nounset\n'));
          expect(
            result.stderrText,
            contains('dash: source: no such file: lib.sh'),
          );
        });
      },
    );

    test(
      'supports errexit, noclobber, pipefail, noexec, and physical mode',
      () async {
        await _withTempDir((Directory tempDir) async {
          final Directory realDir = Directory('${tempDir.path}/real')
            ..createSync();
          Link('${tempDir.path}/link').createSync(realDir.path);

          final DashExecutionResult shellOptionResult = await _runScript(r'''
echo first > out.txt
set -C
echo second > out.txt
echo "clobber=<$?>"
cat out.txt
false | true
echo "plain=<$?>"
set -o pipefail
false | true
echo "pipefail=<$?>"
set -e
false && echo nope
echo guarded
true && false
echo after
''', workingDirectory: tempDir);

          expect(shellOptionResult.exitCode, 1);
          expect(shellOptionResult.shouldExit, isTrue);
          expect(
            shellOptionResult.stdoutText,
            'clobber=<1>\nfirst\nplain=<0>\npipefail=<1>\nguarded\n',
          );
          expect(
            shellOptionResult.stderrText,
            contains('dash: out.txt: cannot overwrite existing file\n'),
          );

          final DashExecutionResult physicalAndNoexecResult = await _runScript(
            r'''
cd link
pwd
cd ..
set -P
cd link
pwd
set -n
echo skipped
''',
            workingDirectory: tempDir,
          );

          expect(physicalAndNoexecResult.exitCode, 0);
          expect(
            physicalAndNoexecResult.stdoutText,
            '${tempDir.path}/link\n${realDir.resolveSymbolicLinksSync()}\n',
          );
          expect(physicalAndNoexecResult.stderrText, isEmpty);
        });
      },
    );

    test('keeps emacs and vi shell options mutually exclusive', () async {
      final DashExecutionResult result = await _runScript(r'''
set -o emacs
test -o emacs
echo $?
set -o vi
test -o emacs
echo $?
test -o vi
echo $?
set +o vi
test -o vi
echo $?
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '0\n1\n0\n1\n');
      expect(result.stderrText, isEmpty);
    });

    test('applies allexport, noglob, and nounset shell options', () async {
      await _withTempDir((Directory tempDir) async {
        File('${tempDir.path}/alpha.txt').writeAsStringSync('a');
        File('${tempDir.path}/beta.txt').writeAsStringSync('b');

        final DashExecutionResult exportAndGlobResult = await _runScript(r'''
set -a
AUTO=exported
sh -c 'printf "<%s>\n" "${AUTO-unset}"'
set -f
echo *
set +f
echo *
''', workingDirectory: tempDir);

        expect(exportAndGlobResult.exitCode, 0);
        expect(
          exportAndGlobResult.stdoutText,
          '<exported>\n*\nalpha.txt beta.txt\n',
        );
        expect(exportAndGlobResult.stderrText, isEmpty);

        final DashExecutionResult nounsetResult = await _runScript(r'''
set -u
echo before
echo "$MISSING"
echo after
''');

        expect(nounsetResult.exitCode, 1);
        expect(nounsetResult.shouldExit, isTrue);
        expect(nounsetResult.stdoutText, 'before\n');
        expect(nounsetResult.stderrText, 'dash: MISSING: unbound variable\n');
      });
    });

    test(
      'sources files in the current shell and restores args after return',
      () async {
        await _withTempDir((Directory tempDir) async {
          final File script = File('${tempDir.path}/sourced.dash')
            ..writeAsStringSync(
              'VALUE=from-source\n'
              'echo "source=<\$1:\$#:\$0>"\n'
              'return 7\n'
              'echo never\n',
            );

          final DashExecutionResult result = await _runScriptWithArgs(
            '''
set -- outer
source ${script.path} inner more
echo "after=<\$VALUE:\$1:\$#:\$0:\$?>"
''',
            arg0: 'main.dash',
            positionalParameters: const <String>['seed'],
            workingDirectory: tempDir,
          );

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'source=<inner:2:main.dash>\nafter=<from-source:outer:1:main.dash:7>\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('supports test and [ builtins for common predicates', () async {
      await _withTempDir((Directory tempDir) async {
        File('${tempDir.path}/file.txt').writeAsStringSync('ok');

        final DashExecutionResult result = await _runScript(r'''
[ -n foo ]
echo $?
[ 3 -gt 2 ]
echo $?
! test -d file.txt
echo $?
[ -f file.txt ]
echo $?
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, '0\n0\n0\n0\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test('supports grouped and extended test expressions', () async {
      await _withTempDir((Directory tempDir) async {
        final String filePath = '${tempDir.path}/file.txt';
        File(filePath)
          ..writeAsStringSync('content')
          ..setLastModifiedSync(DateTime.utc(2024, 1, 1));
        File('${tempDir.path}/newer.txt')
          ..writeAsStringSync('')
          ..setLastModifiedSync(DateTime.utc(2025, 1, 1));
        Link('${tempDir.path}/link.txt').createSync(filePath);

        final DashExecutionResult result = await _runScript(r'''
[ -n foo -a -z "" ]
echo $?
test ! -d file.txt
echo $?
[ \( -f file.txt -o -L link.txt \) -a ! -d file.txt ]
echo $?
[ newer.txt -nt file.txt ]
echo $?
[ file.txt -ot newer.txt ]
echo $?
[ file.txt -ef link.txt ]
echo $?
[ foo != bar -a 3 -ge 3 -a foo \< zoo -a zoo \> foo ]
echo $?
test -o nounset
echo $?
set -u
test -o nounset
echo $?
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, '0\n0\n0\n0\n0\n0\n0\n1\n0\n');
        expect(result.stderrText, isEmpty);
      });
    });

    test(
      'supports rarer test predicates for variables and file metadata',
      () async {
        await _withTempDir((Directory tempDir) async {
          final File file = File('${tempDir.path}/meta.txt')
            ..writeAsStringSync('content');
          file.readAsStringSync();
          file.setLastModifiedSync(
            DateTime.now().toUtc().add(const Duration(seconds: 5)),
          );

          final DashExecutionResult result = await _runScript(r'''
set -- positional
[ -v PWD ]
echo $?
[ -v 1 ]
echo $?
[ -N meta.txt ]
echo $?
[ -O meta.txt ]
echo $?
[ -G meta.txt ]
echo $?
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, '0\n0\n0\n0\n0\n');
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('supports nameref and indexed-array-aware test predicates', () async {
      final DashExecutionResult result = await _runScript(r'''
declare -n ref=target
target=value
declare -a arr
arr[0]=zero
arr[2]=two
[ -R ref ]
echo $?
[ -v ref ]
echo $?
[ -v arr[0] ]
echo $?
[ -v arr[1] ]
echo $?
[ -v arr[@] ]
echo $?
echo "<${ref}:${#arr[@]}:${arr[0]}>"
unset arr[0]
[ -v arr[0] ]
echo $?
[ -v arr[@] ]
echo $?
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '0\n0\n0\n1\n0\n<value:2:zero>\n1\n0\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports declare -A for associative array storage', () async {
      final DashExecutionResult result = await _runScript(r'''
declare -A map
map[alpha]=one
map[beta]='two words'
echo "<${map[alpha]}:${map[beta]}>"
[ -v map[alpha] ]
echo $?
declare -p map
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('<one:two words>\n0\n'));
      expect(
        result.stdoutText,
        contains("declare -A map=([alpha]=one [beta]='two words')\n"),
      );
      expect(result.stderrText, isEmpty);
    });

    test('supports export -p and bash-like unset resolution', () async {
      final DashExecutionResult exportResult = await _runScript(r'''
export -- FOO='two words' BAR
export -p
export -n FOO
echo "<$FOO>"
sh -c 'printf "<%s:%s>\n" "${FOO-unset}" "${BAR-unset}"'
''');

      expect(exportResult.exitCode, 0);
      expect(_nonEmptyLines(exportResult.stdoutText), contains('export BAR'));
      expect(
        _nonEmptyLines(exportResult.stdoutText),
        contains("export FOO='two words'"),
      );
      expect(exportResult.stdoutText, contains('<two words>\n<unset:unset>\n'));
      expect(exportResult.stderrText, isEmpty);

      final DashExecutionResult unsetResult = await _runScript(r'''
foo() { echo function; }
foo=1
unset foo
echo "<${foo-unset}>"
foo
echo "<$?>"
unset foo
foo
echo "<$?>"
''');

      expect(unsetResult.exitCode, 0);
      expect(unsetResult.stdoutText, '<unset>\nfunction\n<0>\n<127>\n');
      expect(unsetResult.stderrText, contains('command not found: foo'));
    });

    test('exports functions to child dash processes', () async {
      final String dartExecutable = Platform.resolvedExecutable;
      final String dashEntrypoint = '${Directory.current.path}/bin/dash.dart';

      final DashExecutionResult result = await _runScript('''
foo() { echo "from-func:\$1"; }
export -f foo
export -pf
$dartExecutable run $dashEntrypoint -c 'foo child'
export -fn foo
$dartExecutable run $dashEntrypoint -c 'foo child'
echo "<\$?>"
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('foo() { echo "from-func:\$1"; }'));
      expect(result.stdoutText, contains('export -f foo\n'));
      expect(result.stdoutText, contains('from-func:child\n'));
      expect(result.stdoutText, contains('<127>\n'));
      expect(result.stderrText, contains('command not found: foo'));
    });
  });

  group('advanced builtins and jobs', () {
    test('supports time and time -p statements', () async {
      final DashExecutionResult result = await _runScript(r'''
time printf 'timed\n'
time -p false
echo $?
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'timed\n1\n');
      expect(result.stderrText, contains('real\t'));
      expect(result.stderrText, contains('user\t'));
      expect(result.stderrText, contains('sys\t'));
      expect(result.stderrText, contains('real '));
      expect(result.stderrText, contains('user '));
      expect(result.stderrText, contains('sys '));
    });

    test('supports TIMEFORMAT custom timing output', () async {
      final DashExecutionResult result = await _runScript(r'''
TIMEFORMAT='real=%R elapsed=%E cpu=%P'
time :
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, isEmpty);
      expect(
        result.stderrText,
        matches(
          RegExp(r'^real=\d+\.\d{3} elapsed=\d+:\d{2}\.\d{2} cpu=\d+\.\d%\n$'),
        ),
      );
    });

    test('supports coprocesses with allocated descriptors', () async {
      final DashShell shell = DashShell();
      try {
        final DashExecutionResult launchResult = await shell.execute(
          r'''coproc CAT { cat; }''',
        );
        expect(launchResult.exitCode, 0);

        final DashExecutionResult descriptorResult = await shell.execute(
          r'''echo "<${CAT[0]}:${CAT[1]}>"''',
        );
        expect(descriptorResult.exitCode, 0);
        expect(descriptorResult.stdoutText, matches(RegExp(r'^<\d+:\d+>\n$')));

        final DashExecutionResult writeResult = await shell.execute(
          r'''echo hello >&${CAT[1]}''',
        );
        expect(writeResult.exitCode, 0);

        final DashExecutionResult readResult = await shell.execute(
          r'''read -u ${CAT[0]} line; echo "<$line>"''',
        );
        expect(readResult.exitCode, 0);
        expect(readResult.stdoutText, '<hello>\n');

        final DashExecutionResult waitResult = await shell.execute('wait');
        expect(waitResult.exitCode, 0);
      } finally {
        await shell.close();
      }
    });

    test('supports printf, eval, and exec builtins', () async {
      final DashExecutionResult result = await _runScript(r'''
printf '%s %d\n' hello 7
printf '%b' 'line\n'
printf -v quoted '%q' 'two words'
eval 'VALUE=42'
echo "<$VALUE:$quoted>"
exec sh -c "printf 'exec\n'; exit 7"
echo after
''');

      expect(result.exitCode, 7);
      expect(result.shouldExit, isTrue);
      expect(result.stdoutText, "hello 7\nline\n<42:'two words'>\nexec\n");
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports builtin, command, type, let, mapfile, and readarray',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
echo() { printf 'function:%s\n' "$*"; }
builtin echo builtin
command echo command
printf '<%s>\n' "$(command -v echo)"
type -t echo
type -p echo
type -a echo
let 'i = 2 + 3' 'i *= 2'
echo "<$i:$?>"
printf 'skip\nalpha\nbeta\n' > input.txt
{fd}< input.txt
mapfile -u $fd -s 1 -n 2 -t lines
readarray -O 2 -t lines <<< $'gamma\ndelta\n'
echo "<${lines[0]}:${lines[1]}:${lines[2]}:${lines[3]}>"
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, contains('builtin\ncommand\n<echo>\n'));
          expect(result.stdoutText, contains('function\n'));
          expect(result.stdoutText, contains('/echo\n'));
          expect(result.stdoutText, contains('echo is a function\n'));
          expect(result.stdoutText, contains('echo is a shell builtin\n'));
          expect(result.stdoutText, contains('<10:0>\n'));
          expect(result.stdoutText, contains('<alpha:beta:gamma:delta>\n'));
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports internal grep over stdin, files, and command lookup',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'alpha\nbeta\nAlpha Beta\n' | grep -in alpha
printf 'red\nblue\nred red\n' > a.txt
printf 'red\n' > b.txt
grep -c red a.txt
grep red a.txt b.txt
printf '<%s>\n' "$(command -v grep)"
command -V grep
type -t grep
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, contains('1:alpha\n3:Alpha Beta\n'));
          expect(result.stdoutText, contains('2\n'));
          expect(result.stdoutText, contains('a.txt:red\n'));
          expect(result.stdoutText, contains('a.txt:red red\n'));
          expect(result.stdoutText, contains('b.txt:red\n'));
          expect(result.stdoutText, contains('<grep>\n'));
          expect(
            result.stdoutText,
            contains('grep is a dash internal command\n'),
          );
          expect(result.stdoutText, contains('internal\n'));
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports fixed-string and only-matching grep behavior in pipelines',
      () async {
        final DashExecutionResult result = await _runScript(r'''
printf 'aba\nbbb\n' | grep -F -o a | cat
printf '<%s>\n' "$?"
grep nope missing.txt
printf '<%s>\n' "$?"
''');

        expect(result.exitCode, 0);
        expect(result.stdoutText, 'a\na\n<0>\n<2>\n');
        expect(
          result.stderrText,
          contains('grep: missing.txt: No such file or directory'),
        );
      },
    );

    test(
      'supports grep file naming, list, context, max-count, and silent error flags',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'alpha\nbeta\n' > single.txt
printf 'hit\nmiss\n' > first.txt
printf 'miss\n' > second.txt
printf 'a\nmatch1\nb\nc\nd\nmatch2\ne\n' > ctx.txt
printf 'keep\nmatch\nstay\n' > invert.txt
printf 'H\n'
grep -H -n alpha single.txt
printf 'h\n'
grep -h hit first.txt second.txt
printf 'lL\n'
grep -l hit first.txt second.txt
grep -L hit first.txt second.txt
printf 'count\n'
grep -m 1 -c match ctx.txt
printf 'invert\n'
grep -m 1 -v match invert.txt
printf 'm\n'
grep -m 1 -n -B1 -A1 match ctx.txt
printf 'C\n'
grep -n -C1 match ctx.txt
printf 's\n'
grep -s nope missing.txt
printf '<%s>\n' "$?"
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'H\n'
            'single.txt:1:alpha\n'
            'h\n'
            'hit\n'
            'lL\n'
            'first.txt\n'
            'second.txt\n'
            'count\n'
            '1\n'
            'invert\n'
            'keep\n'
            'm\n'
            '1-a\n'
            '2:match1\n'
            '3-b\n'
            'C\n'
            '1-a\n'
            '2:match1\n'
            '3-b\n'
            '--\n'
            '5-d\n'
            '6:match2\n'
            '7-e\n'
            's\n'
            '<2>\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports grep recursive include, exclude, and exclude-dir path controls',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
mkdir -p d/skip d/sub
printf 'hit\n' > d/root.txt
printf 'hit\n' > d/root.log
printf 'hit\n' > d/sub/child.txt
printf 'hit\n' > d/skip/ignored.txt
printf 'include\n'
grep -r --include='*.txt' hit d
printf 'exclude\n'
grep -r --exclude='*.log' hit d
printf 'exclude-dir\n'
grep -r --exclude-dir='skip' hit d
printf '<%s>\n' "$?"
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'include\n'
            'd/root.txt:hit\n'
            'd/skip/ignored.txt:hit\n'
            'd/sub/child.txt:hit\n'
            'exclude\n'
            'd/root.txt:hit\n'
            'd/skip/ignored.txt:hit\n'
            'd/sub/child.txt:hit\n'
            'exclude-dir\n'
            'd/root.log:hit\n'
            'd/root.txt:hit\n'
            'd/sub/child.txt:hit\n'
            '<0>\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports grep binary-file modes and match counting parity',
      () async {
        await _withTempDir((Directory tempDir) async {
          await File(
            '${tempDir.path}/bin.dat',
          ).writeAsBytes(<int>[0x78, 0x00, 0x6d, 0x61, 0x74, 0x63, 0x68, 0x0a]);

          final DashExecutionResult result = await _runScript(r'''
printf 'plain\n'
grep match bin.dat
printf '<%s>\n' "$?"
printf 'text\n'
grep -a -o match bin.dat
printf '<%s>\n' "$?"
printf 'nomatch\n'
grep -I -c match bin.dat
printf '<%s>\n' "$?"
printf 'list\n'
grep -l match bin.dat
printf '<%s>\n' "$?"
printf 'listmiss\n'
grep -L match bin.dat
printf '<%s>\n' "$?"
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'plain\n'
            'Binary file bin.dat matches\n'
            '<0>\n'
            'text\n'
            'match\n'
            '<0>\n'
            'nomatch\n'
            '<1>\n'
            'list\n'
            'bin.dat\n'
            '<0>\n'
            'listmiss\n'
            '<0>\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports grep labels, directory modes, and recursive symlink policy',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
mkdir -p real
printf 'hit\n' > real/file.txt
ln -s real linkdir
ln -s real/file.txt linkfile.txt
printf 'label\n'
printf 'hit\n' | grep --label=STDIN -H hit
printf 'dirs\n'
grep -d skip hit real
printf '<%s>\n' "$?"
grep -d recurse hit real
printf '<%s>\n' "$?"
grep --directories=read hit real
printf '<%s>\n' "$?"
printf 'symlinks\n'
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'label\n'
            'STDIN:hit\n'
            'dirs\n'
            '<1>\n'
            'real/file.txt:hit\n'
            '<0>\n'
            '<2>\n'
            'symlinks\n'
            '<1>\n'
            '<1>\n'
            'linkdir/file.txt:hit\n'
            '<0>\n'
            'linkdir/file.txt:hit\n'
            '<0>\n'
            '<1>\n'
            '<1>\n',
          );
          expect(result.stderrText, 'grep: real: Is a directory\n');
        });
      },
    );

    test(
      'supports grep color, byte offsets, null file separators, and null-data mode',
      () async {
        await _withTempDir((Directory tempDir) async {
          await File(
            '${tempDir.path}/records.bin',
          ).writeAsBytes(<int>[0x61, 0x61, 0x00, 0x62, 0x62, 0x00, 0x61, 0x61, 0x00]);

          final DashExecutionResult result = await _runScript(r'''
printf 'alpha beta alpha\n' > text.txt
printf 'alpha\n' > one.txt
printf 'alpha\n' > two.txt
printf 'color\n'
grep --color=always alpha text.txt
printf 'bytes\n'
grep -b -n alpha text.txt
printf 'null\n'
grep --null alpha one.txt two.txt
printf 'null-list\n'
grep -Z -l alpha one.txt two.txt
printf 'z\n'
grep -z aa records.bin
printf 'z-bytes\n'
grep -z -n -b aa records.bin
printf 'z-o\n'
grep -z -o -b aa records.bin
printf 'aliases\n'
grep --line-buffered alpha text.txt
grep --null-data aa records.bin
''', workingDirectory: tempDir);

          final List<int> expected = <int>[
            ...utf8.encode('color\n'),
            ...utf8.encode(
              '\u001b[01;31m\u001b[Kalpha\u001b[m\u001b[K beta \u001b[01;31m\u001b[Kalpha\u001b[m\u001b[K\n',
            ),
            ...utf8.encode('bytes\n1:0:alpha beta alpha\n'),
            ...utf8.encode('null\none.txt'),
            0,
            ...utf8.encode('alpha\n'),
            ...utf8.encode('two.txt'),
            0,
            ...utf8.encode('alpha\n'),
            ...utf8.encode('null-list\none.txt'),
            0,
            ...utf8.encode('two.txt'),
            0,
            ...utf8.encode('z\naa'),
            0,
            ...utf8.encode('aa'),
            0,
            ...utf8.encode('z-bytes\n1:0:aa'),
            0,
            ...utf8.encode('3:6:aa'),
            0,
            ...utf8.encode('z-o\n0:aa\n6:aa\n'),
            ...utf8.encode('aliases\nalpha beta alpha\naa'),
            0,
            ...utf8.encode('aa'),
            0,
          ];

          expect(result.exitCode, 0);
          expect(result.stdoutBytes, expected);
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports grep exclude-from, perl-regexp subset, binary flag ordering, and deeper null-data edges',
      () async {
        await _withTempDir((Directory tempDir) async {
          await File(
            '${tempDir.path}/records.bin',
          ).writeAsBytes(<int>[0x61, 0x61, 0x00, 0x62, 0x62, 0x00, 0x00, 0x63, 0x63, 0x00]);
          await File(
            '${tempDir.path}/bin.dat',
          ).writeAsBytes(<int>[0x78, 0x00, 0x6d, 0x61, 0x74, 0x63, 0x68, 0x0a]);

          final DashExecutionResult result = await _runScript(r'''
mkdir -p d/sub
printf 'hit\n' > d/keep.txt
printf 'hit\n' > d/skip.log
printf 'hit\n' > d/sub/child.txt
printf '*.log\nd/sub/*\n' > exclude.lst
printf 'nums 123 and 45\n' > nums.txt
printf 'exclude\n'
grep -r --exclude-from=exclude.lst hit d
printf 'perl\n'
grep -P -o '\d+' nums.txt
printf 'binary-order\n'
grep -a -U match bin.dat
printf '<%s>\n' "$?"
grep -U -a -o match bin.dat
printf '<%s>\n' "$?"
printf 'z-empty\n'
grep -z '^$' records.bin
printf 'z-invert\n'
grep -z -v '^$' records.bin
printf 'z-null-list\n'
grep -z --null -l bb records.bin
printf 'z-context\n'
grep -z -n -C1 bb records.bin
printf 'z-binary-mode\n'
grep -z --binary-files=without-match bb records.bin
printf '<%s>\n' "$?"
''', workingDirectory: tempDir);

          final List<int> expected = <int>[
            ...utf8.encode('exclude\nd/keep.txt:hit\n'),
            ...utf8.encode('perl\n123\n45\n'),
            ...utf8.encode('binary-order\nBinary file bin.dat matches\n<0>\n'),
            ...utf8.encode('match\n<0>\n'),
            ...utf8.encode('z-empty\n'),
            0,
            ...utf8.encode('z-invert\naa'),
            0,
            ...utf8.encode('bb'),
            0,
            ...utf8.encode('cc'),
            0,
            ...utf8.encode('z-null-list\nrecords.bin'),
            0,
            ...utf8.encode('z-context\n1-aa'),
            0,
            ...utf8.encode('2:bb'),
            0,
            ...utf8.encode('3-'),
            0,
            ...utf8.encode('z-binary-mode\nbb'),
            0,
            ...utf8.encode('<0>\n'),
          ];

          expect(result.exitCode, 0);
          expect(result.stdoutBytes, expected);
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports grep -U, -J, and -M for binary and compressed inputs',
      skip: !_commandExistsSync('bzip2') || !_commandExistsSync('lzma'),
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'aa\n' > plain.txt
bzip2 -c plain.txt > plain.txt.bz2
lzma -c plain.txt > plain.txt.lzma
printf 'binary\n'
grep -U aa plain.txt
printf 'bz2-plain\n'
grep -J aa plain.txt
printf 'bz2-compressed\n'
grep -J aa plain.txt.bz2
printf 'lzma-compressed\n'
grep -M aa plain.txt.lzma
printf 'bz2-stdin\n'
printf 'aa\n' | grep -J aa
printf '<%s>\n' "$?"
printf 'lzma-plain\n'
grep -M aa plain.txt
printf '<%s>\n' "$?"
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'binary\n'
            'aa\n'
            'bz2-plain\n'
            'aa\n'
            'bz2-compressed\n'
            'aa\n'
            'lzma-compressed\n'
            'aa\n'
            'bz2-stdin\n'
            '<1>\n'
            'lzma-plain\n'
            '<2>\n',
          );
          expect(
            result.stderrText,
            'grep: (standard input): Illegal seek\n'
            'grep: plain.txt: Undefined error: 0\n',
          );
        });
      },
    );

    test(
      'supports internal awk over stdin, files, counters, and command lookup',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'alpha beta\ngamma delta\n' | awk '{ print $1 }'
printf 'one:two\nthree:four\n' > input.txt
awk -F: '{ print $2 }' input.txt
printf 'apple\npear\n' | awk '/^a/'
printf 'a|b|c|' | awk -v RS='|' '{ print $0 }'
printf 'left:right\n' | awk 'BEGIN { FS=":" } { print $2 }'
printf 'a b\n' | awk 'BEGIN { OFS=":" } { $2="x"; print }'
printf '<%s>\n' "$(command -v awk)"
command -V awk
type -t awk
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, contains('alpha\ngamma\n'));
          expect(result.stdoutText, contains('two\nfour\n'));
          expect(result.stdoutText, contains('apple\n'));
          expect(result.stdoutText, contains('a\nb\nc\n'));
          expect(result.stdoutText, contains('right\n'));
          expect(result.stdoutText, contains('a:x\n'));
          expect(result.stdoutText, contains('<awk>\n'));
          expect(
            result.stdoutText,
            contains('awk is a dash internal command\n'),
          );
          expect(result.stdoutText, contains('internal\n'));
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports awk BEGIN and END rules, -v, -f, and FILENAME/FNR/NR',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'alpha one\nbeta two\n' > a.txt
printf 'gamma three\n' > b.txt
cat > prog.awk <<'EOF'
BEGIN { print prefix }
{ print FILENAME, FNR, NR, $1 }
END { print "done", NR }
EOF
awk -v prefix=start -f prog.awk a.txt b.txt
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'start\na.txt 1 1 alpha\na.txt 2 2 beta\nb.txt 1 3 gamma\ndone 3\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports awk expressions, if, printf, next, arrays, and string builtins',
      () async {
        final DashExecutionResult result = await _runScript(r'''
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
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '13 alpha B alpha\nred blu 2 X B X\nlow left\nbeta:25\nB 20\nsum=30\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports awk loops, range patterns, array iteration, more builtins, and user functions',
      () async {
        final DashExecutionResult result = await _runScript(r'''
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
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          'range a\nrange b\n0 1\n18\n3 4 4 3\nabc ABC 3 0007\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports awk exit, getline, redirected print/printf, system, and function local array behavior',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            '0\n1 side-a\n1 side-a\nextra 1 main2\ninner-7 outer 7\nFILE:\nfirst\nsecond\n!\nSYSTEM:\nsystem-ok\nSTATUS:<3>\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports awk do-while, nextfile, ternary, power, and increment operators',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'sum-ok 2 3 2\n8 16\nfirst.txt a1\nsecond.txt b1\nseen 2\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports awk ARGC, ARGV, ENVIRON, CONVFMT, OFMT, and numeric-string semantics',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            '2 awk vals.txt\n1\n0 1 1\nT F\n1.23 1.235\n1 F\n0 T\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports awk pipes, fflush, arithmetic builtins, and parser/splitting edge cases',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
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
  printf "%.3f %.3f %.3f %.3f %.3f\n", atan2(0, -1), cos(0), sin(0), log(exp(1)), sqrt(9) > "awk.math"
  srand(7)
  first = rand()
  srand(7)
  second = rand()
  print (first == second), srand(11) >> "awk.math"
}
'
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            'a 1\n3 a b c\n1 pipe-1\n1 pipe-2\n0 pipe-2\n0\n0\n0\n',
          );
          expect(result.stderrText, isEmpty);
          expect(
            File('${tempDir.path}/awk.pipe').readAsStringSync(),
            'alpha\nbeta\ngamma\n',
          );
          expect(
            File('${tempDir.path}/awk.math').readAsStringSync(),
            '3.142 1.000 0.000 1.000 3.000\n1 7\n',
          );
        });
      },
    );

    test(
      'supports awk assignment operands, ARGV-driven input iteration, getline parity, and printf star width/precision',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            '<BEGIN::>\n'
            'first.txt:1:1:1::one\n'
            'second.txt:1:2:1:2:two\n'
            '<END:1:2>\n'
            'ARGV first.txt 1 1 one\n'
            'ARGV second.txt 1 2 two\n'
            '-1\n'
            '1 one\n'
            '0 one\n'
            '0\n'
            '1 one\n'
            '1 x\n'
            '1 y\n'
            '0 y\n'
            '0\n'
            '1 x\n'
            '0\n'
            '[    3.14][x     ][abc]\n'
            '100.3\n'
            '[a]\n'
            '[b]\n'
            '[c\n'
            ']\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'rejects invalid awk next, nextfile, return, and reserved-word parser contexts',
      () async {
        final DashExecutionResult beginNext = await _runScript(
          r'''awk 'BEGIN { next }' ''',
        );
        expect(beginNext.exitCode, 2);
        expect(beginNext.stderrText, contains('next'));

        final DashExecutionResult beginNextfile = await _runScript(
          r'''awk 'BEGIN { nextfile }' ''',
        );
        expect(beginNextfile.exitCode, 2);
        expect(beginNextfile.stderrText, contains('nextfile'));

        final DashExecutionResult topReturn = await _runScript(
          r'''awk '{ return }' ''',
        );
        expect(topReturn.exitCode, 2);
        expect(topReturn.stderrText, contains('return'));

        final DashExecutionResult functionNext = await _runScript(
          r'''awk 'function f() { next } BEGIN { f() }' ''',
        );
        expect(functionNext.exitCode, 2);
        expect(functionNext.stderrText, contains('function'));

        final DashExecutionResult reservedName = await _runScript(
          r'''awk 'function if() { print 1 } BEGIN { if() }' ''',
        );
        expect(reservedName.exitCode, 2);
        expect(reservedName.stderrText, contains('reserved word'));

        final DashExecutionResult reservedParam = await _runScript(
          r'''awk 'function f(for) { print for } BEGIN { f(1) }' ''',
        );
        expect(reservedParam.exitCode, 2);
        expect(reservedParam.stderrText, contains('reserved word'));
      },
    );

    test(
      'supports awk newline separators around control-flow bodies and regex-versus-division parsing',
      () async {
        final DashExecutionResult result = await _runScript(r'''
awk 'BEGIN {
  if (1)
    print "if-body"
  else
    print "if-else"
  if (1) print "semi-then"; else print "semi-else"
  for (i = 0; i < 2; i++)
    print "for", i
  x = 8 / 2 / 2
  print x
  print (/a/ ? 8 : 4) / 2
  r = /a/
  print r
}'
''');

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          'if-body\nsemi-then\nfor 0\nfor 1\n2\n2\n0\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports awk RS and FS edge cases plus name-collision restrictions',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            '3 <a> <> <b>\n'
            '2 <a> <b> <>\n'
            '4 <a> <b> <c> <d>\n'
            '2 <e> <f> <> <>\n'
            '[a]\n[b]\n[c]\n'
            '[a]\n[b]\n[c]\n'
            '[a]\n[b]\n[c]\n'
            'NR 0\n'
            '0 0 0 -1 <a>\n'
            '0 0 0 -1 <b\n'
            '>\n',
          );
          expect(result.stderrText, isEmpty);

          final DashExecutionResult scalarArrayCollision = await _runScript(
            r'''awk 'BEGIN { a["x"] = 1; a = 2 }' ''',
            workingDirectory: tempDir,
          );
          expect(scalarArrayCollision.exitCode, 2);
          expect(scalarArrayCollision.stderrText, contains('array'));

          final DashExecutionResult functionScalarCollision = await _runScript(
            r'''awk 'function f(){return 1} BEGIN { f = 2 }' ''',
            workingDirectory: tempDir,
          );
          expect(functionScalarCollision.exitCode, 2);
          expect(functionScalarCollision.stderrText, contains('function'));

          final DashExecutionResult functionArrayCollision = await _runScript(
            r'''awk 'function f(){return 1} BEGIN { f["x"] = 1 }' ''',
            workingDirectory: tempDir,
          );
          expect(functionArrayCollision.exitCode, 2);
          expect(functionArrayCollision.stderrText, contains('function'));

          final DashExecutionResult specialFunctionName = await _runScript(
            r'''awk 'function NF() { print 1 } BEGIN { NF() }' ''',
            workingDirectory: tempDir,
          );
          expect(specialFunctionName.exitCode, 2);
          expect(specialFunctionName.stderrText, contains('special variable'));

          final DashExecutionResult duplicateParam = await _runScript(
            r'''awk 'function f(x, x) { print x } BEGIN { f(1, 2) }' ''',
            workingDirectory: tempDir,
          );
          expect(duplicateParam.exitCode, 2);
          expect(duplicateParam.stderrText, contains('duplicate parameter'));
        });
      },
    );

    test(
      'supports awk tuple membership and tighter uninitialized scalar, array, and field semantics',
      () async {
        final DashExecutionResult result = await _runScript(r'''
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

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '1 0\n'
          '1 1 1 0\n'
          '1 1 1 0\n'
          '1 0 1 0\n'
          '1 0 1 0\n'
          '1 0 1 0\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports awk ERE escape handling and tighter printf conversions',
      () async {
        final DashExecutionResult result = await _runScript(r'''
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

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '1 0\n'
          '1 1 1\n'
          '1 1 1\n'
          '2 a b\n'
          '[+7][ 7][0xf][017][][][][15][3.500000e+00][3.500000E+00]\n'
          '[0][][  012][12   ]\n',
        );
        expect(result.stderrText, isEmpty);
      },
    );

    test(
      'supports awk replacement corner cases, match state updates, and stream handle reuse',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
awk '
BEGIN {
  s = "abc"; print sub(/b/, "\\&", s), "<" s ">"
  s = "abc"; print sub(/b/, "\\\\&", s), "<" s ">"
  s = "abc"; print sub(/b/, "\\\\\\&", s), "<" s ">"
  s = "abc"; print sub(/b/, "\\q", s), "<" s ">"
  s = "abc"; print sub(/b/, "\\\\q", s), "<" s ">"
  print match("abc", /x/), RSTART, RLENGTH
  print match("", //), RSTART, RLENGTH
  print match("abc", /$/, m), RSTART, RLENGTH, (0 in m), "<" m[0] ">", length(m)
  print match("abc", /x/, m), RSTART, RLENGTH, length(m)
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(
            result.stdoutText,
            '1 <a&c>\n'
            '1 <a\\bc>\n'
            '1 <a\\&c>\n'
            '1 <a\\qc>\n'
            '1 <a\\\\qc>\n'
            '0 0 -1\n'
            '1 1 0\n'
            '4 4 0 1 <> 3\n'
            '0 0 -1 0\n'
            '0\n'
            '0\n'
            '-1\n'
            '1 x\n'
            '0\n'
            '1 a\n'
            '0\n'
            '1 a\n'
            '0\n'
            'a0\n'
            '0\n'
            '-1\n',
          );
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports awk local formal semantics and preserves caller parameters across nested calls',
      () async {
        final DashExecutionResult result = await _runScript(r'''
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

        expect(result.exitCode, 0);
        expect(result.stdoutText, '1 1\n4\n12\n7\n12\n5\n5\n7\n7 1\n');
        expect(result.stderrText, isEmpty);
      },
    );

    test('rejects awk formal and global naming conflicts from the spec', () async {
      final DashExecutionResult parameterConflict = await _runScript(
        r'''awk 'function outer(later) { return later } function later() { return 1 } BEGIN { print outer() }' ''',
      );
      expect(parameterConflict.exitCode, 2);
      expect(
        parameterConflict.stderrText,
        contains('conflicts with function name'),
      );

      final DashExecutionResult globalConflict = await _runScript(
        r'''awk 'function f() { return 1 } BEGIN { value = 1; f = value }' ''',
      );
      expect(globalConflict.exitCode, 2);
      expect(
        globalConflict.stderrText,
        contains('conflicts with function name'),
      );

      final DashExecutionResult scalarArrayConflict = await _runScript(
        r'''awk 'function takes_array(a) { a[1] = 1 } function outer(x) { print x; takes_array(x) } BEGIN { outer() }' ''',
      );
      expect(scalarArrayConflict.exitCode, 2);
      expect(
        scalarArrayConflict.stderrText,
        contains('both a scalar and an array'),
      );
    });

    test(
      'supports internal sed over stdin, files, and command lookup',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
printf 'one\ntwo\nthree\n' | sed -n '2p'
printf 'foo\n' | sed 's/o/O/g'
printf 'alpha\nbeta\ngamma\n' > input.txt
sed -e '1i before' -e '2a after' input.txt
printf '<%s>\n' "$(command -v sed)"
command -V sed
type -t sed
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, contains('two\n'));
          expect(result.stdoutText, contains('fOO\n'));
          expect(
            result.stdoutText,
            contains('before\nalpha\nbeta\nafter\ngamma\n'),
          );
          expect(result.stdoutText, contains('<sed>\n'));
          expect(
            result.stdoutText,
            contains('sed is a dash internal command\n'),
          );
          expect(result.stdoutText, contains('internal\n'));
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('supports sed script files, ranges, change, quit, and next', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
printf '2,3c changed\n' > script.sed
printf 'a\nb\nc\nd\n' | sed -f script.sed
printf 'a\nb\nc\n' | sed '2q'
printf 'a\nb\nc\n' | sed -n 'n;p'
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stdoutText, contains('a\nchanged\nd\n'));
        expect(result.stdoutText, contains('a\nb\n'));
        expect(result.stdoutText, contains('b\n'));
        expect(result.stderrText, isEmpty);
      });
    });

    test(
      'supports sed hold space, labels, test branches, and cumulative addresses',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, contains('left\n'));
          expect(result.stdoutText, contains('left\nright\n'));
          expect(result.stdoutText, contains('hit\nmiss\n'));
          expect(result.stdoutText, contains('ok\n'));
          expect(result.stdoutText, contains('b1\n'));
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test('supports sed grouped blocks and address negation', () async {
      final DashExecutionResult result = await _runScript(r'''
printf 'a\nb\nc\nd\n' | sed -n '2,3!p'
printf 'x1\nx2\nx3\n' | sed -n '2,3{ s/x/X/; p; }'
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, contains('a\nd\n'));
      expect(result.stdoutText, contains('X2\nX3\n'));
      expect(result.stderrText, isEmpty);
    });

    test('supports sed multiline pattern-space commands N, D, and P', () async {
      final DashExecutionResult result = await _runScript(r'''
printf 'a\nb\nc\n' | sed -n 'N;P;D'
printf 'a\nb\n' | sed -n 'N;p'
printf 'a\n' | sed 'N'
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'a\nb\na\nb\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports sed r, w, y, =, l plus substitute flags and -E/-i options',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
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
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, contains('ab\tc\nSIDE\n'));
          expect(result.stdoutText, contains('1\n'));
          expect(result.stdoutText, contains(r'ab\tc$'));
          expect(result.stdoutText, contains('xyc\n'));
          expect(result.stdoutText, contains('abc\n'));
          expect(result.stdoutText, contains('Abc\n'));
          expect(result.stdoutText, contains('abAb\n'));
          expect(result.stdoutText, contains('b\n'));
          expect(result.stdoutText, contains('(b)\n'));
          expect(result.stdoutText, contains('<d><c>\n'));
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports sed l formatting quirks, block separators, and BSD-style option corners',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
python3 -c "from pathlib import Path; Path('control.txt').write_bytes(bytes([97,12,98,11,98,8,13,7,10]))"
python3 -c "from pathlib import Path; Path('long.txt').write_text('x'*90 + '\n')"
sed -n 'l' control.txt
sed -n 'l' long.txt
printf 'a\nb\n' | sed -n '1{;=;p;};2{p;}'
printf '(a)\n' | sed -r 's/(a)/b/'
''', workingDirectory: tempDir);

          expect(result.exitCode, 0);
          expect(result.stdoutText, contains(r'a\fb\vb\b\r\a$'));
          expect(
            result.stdoutText,
            contains(
              'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\\\n'
              'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx\$',
            ),
          );
          expect(result.stdoutText, contains('1\na\nb\n'));
          expect(result.stdoutText, contains('(b)\n'));
          expect(result.stderrText, isEmpty);
        });
      },
    );

    test(
      'supports caller, dirs, pushd, popd, hash, help, times, and kill',
      () async {
        await _withTempDir((Directory tempDir) async {
          final Directory aDir = Directory('${tempDir.path}/a')..createSync();
          final Directory bDir = Directory('${tempDir.path}/b')..createSync();
          final DashShell shell = DashShell(
            environment: DashEnvironment(workingDirectory: tempDir),
          );
          try {
            final DashExecutionResult directoryResult = await shell.execute('''
pushd ${aDir.path}
dirs -p
pushd ${bDir.path}
dirs -v
popd
echo "<\$PWD>"
''');
            expect(directoryResult.exitCode, 0);
            expect(directoryResult.stdoutText, contains(aDir.path));
            expect(directoryResult.stdoutText, contains(bDir.path));
            expect(directoryResult.stdoutText, contains('<${aDir.path}>'));

            final DashExecutionResult builtinResult = await shell.execute(r'''
outer() { inner; }
inner() { caller; caller 1; }
outer
hash sh
hash -t sh
help hash times caller
times
''');
            expect(builtinResult.exitCode, 0);
            expect(builtinResult.stdoutText, contains('0 inner dash'));
            expect(builtinResult.stdoutText, contains('0 outer dash'));
            expect(builtinResult.stdoutText, contains('/sh'));
            expect(
              builtinResult.stdoutText,
              contains('hash: remember or print resolved command paths'),
            );
            expect(
              builtinResult.stdoutText,
              contains('times: print accumulated shell timing data'),
            );
            expect(
              RegExp(
                r'\d+m\d+\.\d{3}s \d+m\d+\.\d{3}s\n\d+m\d+\.\d{3}s \d+m\d+\.\d{3}s\n',
              ).hasMatch(builtinResult.stdoutText),
              isTrue,
            );

            await shell.execute(r'''sh -c 'sleep 5' &''');
            await _eventually(
              () => shell.execute('jobs -p'),
              (DashExecutionResult result) =>
                  result.stdoutText.trim().isNotEmpty,
            );
            final DashExecutionResult killResult = await shell.execute(
              'kill %1',
            );
            expect(killResult.exitCode, 0);

            final DashExecutionResult waitResult = await shell.execute(
              'wait %1',
            );
            expect(waitResult.exitCode, isNot(0));
          } finally {
            await shell.close();
          }
        });
      },
    );

    test('supports kill -l name and status conversions', () async {
      final DashExecutionResult result = await _runScript(r'''
kill -l TERM
kill -l 15
kill -l 143
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '15\nTERM\nTERM\n');
      expect(result.stderrText, isEmpty);
    });

    test(
      'supports aliases, getopts, disown, and richer hash lookup behavior',
      () async {
        final DashShell shell = DashShell();
        try {
          await shell.execute('shopt -s expand_aliases');

          final DashExecutionResult aliasQuery = await shell.execute(r"""
alias ll='echo hello world'
command -v ll
command -V ll
type -t ll
alias ll
""");
          expect(aliasQuery.exitCode, 0);
          expect(
            aliasQuery.stdoutText,
            contains("alias ll='echo hello world'"),
          );
          expect(
            aliasQuery.stdoutText,
            contains("ll is aliased to `echo hello world`"),
          );
          expect(aliasQuery.stdoutText, contains('alias\n'));

          final DashExecutionResult aliasExpansion = await shell.execute('ll');
          expect(aliasExpansion.exitCode, 0);
          expect(aliasExpansion.stdoutText, 'hello world\n');

          final DashExecutionResult unaliasResult = await shell.execute(r'''
unalias ll
command -v ll
echo "<$?>"
''');
          expect(unaliasResult.exitCode, 0);
          expect(unaliasResult.stdoutText, '<1>\n');

          final DashExecutionResult hashResult = await shell.execute(r'''
hash -p /bin/echo shout
hash -t shout
shout hi
hash -d shout
hash -t shout
echo "<$?>"
''');
          expect(hashResult.exitCode, 0);
          expect(hashResult.stdoutText, contains('/bin/echo\n'));
          expect(hashResult.stdoutText, contains('hi\n'));
          expect(hashResult.stdoutText, contains('<1>\n'));

          final DashExecutionResult getoptsResult = await shell.execute(r'''
set -- -ab
OPTIND=1
getopts "ab" opt
echo "<$opt:${OPTARG-unset}:$OPTIND:$?>"
getopts "ab" opt
echo "<$opt:${OPTARG-unset}:$OPTIND:$?>"
getopts "ab" opt
echo "<$opt:${OPTARG-unset}:$OPTIND:$?>"
set -- -z
OPTIND=1
getopts ":ab:" opt
echo "<$opt:${OPTARG-unset}:$OPTIND:$?>"
''');
          expect(getoptsResult.exitCode, 0);
          expect(
            getoptsResult.stdoutText,
            '<a:unset:1:0>\n<b:unset:2:0>\n<?:unset:2:1>\n<?:z:2:0>\n',
          );

          await shell.execute(r'''sh -c 'sleep 5' &''');
          await _eventually(
            () => shell.execute('jobs -p'),
            (DashExecutionResult result) => result.stdoutText.trim().isNotEmpty,
          );
          final DashExecutionResult disownResult = await shell.execute(r'''
disown %1
jobs -p
''');
          expect(disownResult.exitCode, 0);
          expect(disownResult.stdoutText.trim(), isEmpty);
        } finally {
          await shell.close();
        }
      },
    );

    test(
      'supports enable, history, and fc against shared shell session state',
      () async {
        await _withTempDir((Directory tempDir) async {
          final File editor = File('${tempDir.path}/fc-edit.sh')
            ..writeAsStringSync(r'''#!/bin/sh
tmp="$1.tmp"
sed 's/two/TWO/' "$1" > "$tmp"
mv "$tmp" "$1"
''');
          Process.runSync('chmod', <String>['+x', editor.path]);

          final DashShell shell = DashShell(
            environment: DashEnvironment(
              workingDirectory: tempDir,
              variables: <String, String>{
                'HOME': tempDir.path,
                'HISTFILE': '${tempDir.path}/.history',
                'FCEDIT': editor.path,
              },
            ),
          );
          try {
            final DashExecutionResult enableResult = await shell.execute(r'''
enable -n echo
type -t echo
builtin echo hidden
printf '<%s>\n' "$?"
enable echo
type -t echo
echo restored
''');
            expect(enableResult.exitCode, 0);
            expect(enableResult.stdoutText, 'file\n<1>\nbuiltin\nrestored\n');
            expect(
              enableResult.stderrText,
              contains('builtin: echo: not a shell builtin'),
            );

            await shell.execute(r'''history -c''');
            await shell.execute(r"""history -s 'echo one'""");
            await shell.execute(r"""history -s 'echo two'""");

            final DashExecutionResult historyResult = await shell.execute(r'''
history
history 1
history -p "echo !!"
history -w
history -c
history -r
history
history -d 1
history
''');
            expect(historyResult.exitCode, 0);
            expect(
              historyResult.stdoutText,
              contains('    1  echo one\n    2  echo two\n'),
            );
            expect(historyResult.stdoutText, contains('    2  echo two\n'));
            expect(historyResult.stdoutText, contains('echo echo two\n'));
            expect(shell.historySnapshot(), <String>['echo two']);

            await shell.execute(r"""history -s 'echo two'""");
            final DashExecutionResult fcList = await shell.execute(
              r'''fc -ln 1 2''',
            );
            expect(fcList.exitCode, 0);
            expect(fcList.stdoutText, '\t echo two\n\t echo two\n');

            final DashExecutionResult fcSubstitute = await shell.execute(
              r'''fc -s two=TWO -1''',
            );
            expect(fcSubstitute.exitCode, 0);
            expect(fcSubstitute.stdoutText, 'TWO\n');
            expect(fcSubstitute.stderrText, 'echo TWO\n');

            await shell.execute(r"""history -s 'echo two'""");
            final DashExecutionResult fcEdit = await shell.execute(
              r"""fc 'echo two'""",
            );
            expect(fcEdit.exitCode, 0);
            expect(fcEdit.stdoutText, 'TWO\n');
            expect(fcEdit.stderrText, isEmpty);
          } finally {
            await shell.close();
          }
        });
      },
    );

    test('supports umask reporting and symbolic updates', () async {
      final DashExecutionResult result = await _runScript(r'''
umask 022
umask
umask -S
umask -p
umask u=rwx,g=rx,o=
umask
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, '0022\nu=rwx,g=rx,o=rx\numask 0022\n0027\n');
      expect(result.stderrText, isEmpty);
    });

    test('applies Dash umask to spawned external child processes', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
umask 077
sh -c ': > child.txt'
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(result.stderrText, isEmpty);

        final FileStat stat = FileStat.statSync('${tempDir.path}/child.txt');
        expect(stat.mode & 0x1FF, 0x180);
      });
    });

    test(
      'enforces interpreter-managed ulimit open-file limits for allocated descriptors',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashShell shell = DashShell(
            environment: DashEnvironment(
              workingDirectory: tempDir,
              variables: <String, String>{'HOME': tempDir.path},
            ),
          );
          try {
            final DashExecutionResult configure = await shell.execute(
              'ulimit -n 4',
            );
            expect(configure.exitCode, 0);

            final DashExecutionResult firstOpen = await shell.execute(
              '{left}> first.txt',
            );
            expect(firstOpen.exitCode, 0);

            final DashExecutionResult secondOpen = await shell.execute(
              '{right}> second.txt',
            );
            expect(secondOpen.exitCode, 1);
            expect(
              secondOpen.stderrText,
              contains('too many open file descriptors'),
            );
          } finally {
            await shell.close();
          }
        });
      },
    );

    test(
      'enforces interpreter-managed file-size limits for shell writes',
      () async {
        await _withTempDir((Directory tempDir) async {
          final DashExecutionResult result = await _runScript(r'''
ulimit -f 1
printf 'x%.0s' {1..1100} > limited.txt
''', workingDirectory: tempDir);

          expect(result.exitCode, 1);
          expect(result.stdoutText, isEmpty);
          expect(result.stderrText, contains('file size limit exceeded'));
        });
      },
    );

    test(
      'reports suspend as unsupported without interpreter job control handoff',
      () async {
        final DashExecutionResult result = await _runScript(r'''suspend''');

        expect(result.exitCode, 1);
        expect(result.stdoutText, isEmpty);
        expect(result.stderrText, contains('cannot suspend: no job control'));
      },
    );

    test('supports read with here strings, arrays, raw mode, and -u', () async {
      await _withTempDir((Directory tempDir) async {
        final DashExecutionResult result = await _runScript(r'''
read first second <<< 'alpha beta gamma'
echo "<$first:$second>"
read -a parts <<< 'one two'
echo "<${parts[0]}:${parts[1]}>"
echo 'fd left right' > input.txt
{fd}< input.txt
read -u $fd left right
echo "<$left:$right>"
read -r raw <<< 'path\name'
echo "<$raw>"
''', workingDirectory: tempDir);

        expect(result.exitCode, 0);
        expect(
          result.stdoutText,
          '<alpha:beta gamma>\n<one:two>\n<fd:left right>\n<path\\name>\n',
        );
        expect(result.stderrText, isEmpty);
      });
    });

    test('supports ERR, RETURN, and EXIT traps', () async {
      final DashExecutionResult result = await _runScript(r'''
trap 'echo "err:$?"' ERR
trap 'echo "exit:$?"' EXIT
false
trap - ERR
trap 'echo "return:$?"' RETURN
f() { return 7; }
f
''');

      expect(result.exitCode, 7);
      expect(result.stdoutText, 'err:1\nreturn:7\nexit:7\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports DEBUG traps with prior statement status', () async {
      final DashExecutionResult result = await _runScript(r'''
trap 'echo "debug:$?"' DEBUG
false
echo after
''');

      expect(result.exitCode, 0);
      expect(result.stdoutText, 'debug:0\ndebug:1\nafter\n');
      expect(result.stderrText, isEmpty);
    });

    test('supports watchable POSIX signal traps and trap -l', () async {
      final DashShell shell = DashShell();
      try {
        final DashExecutionResult configure = await shell.execute(
          r'''trap 'echo "sig:$?"' USR1''',
        );
        expect(configure.exitCode, 0);

        final DashExecutionResult listed = await shell.execute('trap -l');
        expect(listed.stdoutText, contains('USR1'));
        expect(listed.stdoutText, contains('PIPE'));
        expect(listed.stdoutText, contains('TERM'));

        expect(Process.killPid(pid, ProcessSignal.sigusr1), isTrue);
        final DashExecutionResult trapped = await _eventually(
          () => shell.execute(':'),
          (DashExecutionResult result) => result.stdoutText.contains('sig:0\n'),
        );
        expect(trapped.exitCode, 0);
        expect(trapped.stdoutText, 'sig:0\n');

        final DashExecutionResult printed = await shell.execute('trap -p USR1');
        expect(printed.stdoutText, contains('trap -- \'echo "sig:\$?"\' USR1'));
      } finally {
        await shell.close();
      }
    });

    test(
      'tracks background jobs across shell executions with jobs, bg, and wait',
      () async {
        final DashShell shell = DashShell();
        try {
          final DashExecutionResult launchResult = await shell.execute(
            r'''sh -c 'sleep 0.1; printf "job\n"' &''',
          );
          expect(launchResult.exitCode, 0);

          final DashExecutionResult jobsResult = await shell.execute('jobs');
          expect(jobsResult.exitCode, 0);
          expect(jobsResult.stdoutText, contains('[1]+ Running '));
          final DashExecutionResult pidList = await _eventually(
            () => shell.execute('jobs -p'),
            (DashExecutionResult result) => result.stdoutText.trim().isNotEmpty,
          );
          expect(int.parse(pidList.stdoutText.trim()), greaterThan(0));

          final DashExecutionResult bgResult = await shell.execute('bg %1');
          expect(bgResult.exitCode, 0);
          expect(bgResult.stdoutText, contains('[1] '));

          final DashExecutionResult waitResult = await shell.execute('wait %1');
          expect(waitResult.exitCode, 0);
          expect(waitResult.stdoutText, 'job\n');

          final DashExecutionResult finalJobsResult = await shell.execute(
            'jobs',
          );
          expect(finalJobsResult.exitCode, 0);
          expect(finalJobsResult.stdoutText, isEmpty);
        } finally {
          await shell.close();
        }
      },
    );

    test('supports fg and propagates waited job exit status', () async {
      final DashShell shell = DashShell();
      try {
        await shell.execute(r'''sh -c 'printf "fg-job\n"' &''');
        final DashExecutionResult fgResult = await shell.execute('fg');
        expect(fgResult.exitCode, 0);
        expect(fgResult.stdoutText, contains('fg-job\n'));
      } finally {
        await shell.close();
      }

      final DashShell waitShell = DashShell();
      try {
        await waitShell.execute(r'''sh -c 'exit 7' &''');
        final DashExecutionResult waitResult = await waitShell.execute('wait');
        expect(waitResult.exitCode, 7);
        expect(waitResult.stdoutText, isEmpty);
        expect(waitResult.stderrText, isEmpty);
      } finally {
        await waitShell.close();
      }
    });

    test(
      'returns control when a foregrounded job is interactively stopped and resumed',
      () async {
        final DashShell shell = DashShell();
        try {
          await shell.execute(
            r'''sh -c 'sleep 0.5; printf "resume-job\n"' &''',
          );
          final Future<DashExecutionResult> fgFuture = shell.execute('fg');

          final bool handled = await _eventually(
            () => shell.dispatchInteractiveSignal(ProcessSignal.sigtstp),
            (bool value) => value,
          );
          expect(handled, isTrue);

          final DashExecutionResult fgResult = await fgFuture;
          expect(fgResult.exitCode, 148);
          expect(
            fgResult.stdoutText,
            contains("sh -c 'sleep 0.5; printf \"resume-job\\n\"'"),
          );
          expect(fgResult.stdoutText, isNot(contains('resume-job\n')));

          final DashExecutionResult stoppedJobs = await _eventually(
            () => shell.execute('jobs -s'),
            (DashExecutionResult result) =>
                result.stdoutText.contains('Stopped'),
          );
          expect(stoppedJobs.stdoutText, contains('Stopped'));

          final DashExecutionResult bgResult = await shell.execute('bg');
          expect(bgResult.exitCode, 0);

          final DashExecutionResult waitResult = await shell.execute('wait');
          expect(waitResult.exitCode, 0);
          expect(waitResult.stdoutText, 'resume-job\n');
        } finally {
          await shell.close();
        }
      },
    );

    test('resumes self-stopped jobs with bg and fg', () async {
      final DashShell bgShell = DashShell();
      try {
        await bgShell.execute(
          r'''sh -c 'kill -STOP $$; printf "bg-job\n"' &''',
        );
        final DashExecutionResult jobList = await _eventually(
          () => bgShell.execute('jobs'),
          (DashExecutionResult result) => result.stdoutText.contains('[1]+'),
        );
        expect(jobList.stdoutText, contains('[1]+'));

        final DashExecutionResult pidList = await _eventually(
          () => bgShell.execute('jobs -p'),
          (DashExecutionResult result) => result.stdoutText.trim().isNotEmpty,
        );
        expect(int.parse(pidList.stdoutText.trim()), greaterThan(0));

        final DashExecutionResult bgResult = await bgShell.execute('bg %1');
        expect(bgResult.exitCode, 0);

        final DashExecutionResult waitResult = await bgShell.execute('wait %1');
        expect(waitResult.exitCode, 0);
        expect(waitResult.stdoutText, 'bg-job\n');
      } finally {
        await bgShell.close();
      }

      final DashShell fgShell = DashShell();
      try {
        await fgShell.execute(
          r'''sh -c 'kill -STOP $$; printf "fg-stop\n"' &''',
        );
        final DashExecutionResult jobList = await _eventually(
          () => fgShell.execute('jobs'),
          (DashExecutionResult result) => result.stdoutText.contains('fg-stop'),
        );
        expect(jobList.stdoutText, contains('fg-stop'));

        final DashExecutionResult pidList = await _eventually(
          () => fgShell.execute('jobs -p'),
          (DashExecutionResult result) => result.stdoutText.trim().isNotEmpty,
        );
        expect(int.parse(pidList.stdoutText.trim()), greaterThan(0));

        final DashExecutionResult fgResult = await fgShell.execute('fg');
        expect(fgResult.exitCode, 0);
        expect(fgResult.stdoutText, contains('fg-stop\n'));
      } finally {
        await fgShell.close();
      }
    });

    test('emits interactive job notifications on the next prompt', () async {
      final DashShell shell = DashShell();
      try {
        await shell.execute(r'''sh -c 'sleep 0.05' &''');
        final DashExecutionResult notificationResult = await _eventually(
          () => shell.execute(':', interactive: true),
          (DashExecutionResult result) => result.stderrText.contains('Done'),
        );

        expect(notificationResult.exitCode, 0);
        expect(notificationResult.stderrText, contains('Done'));
      } finally {
        await shell.close();
      }
    });
  });

  group('interactive shell modes', () {
    test('supports interactive history and history expansion', () async {
      final DashShell shell = DashShell();

      final DashExecutionResult configure = await shell.execute(
        'set -o history -o histexpand',
      );
      final DashExecutionResult first = await shell.execute(
        'echo first',
        interactive: true,
      );
      final DashExecutionResult second = await shell.execute(
        '!!',
        interactive: true,
      );
      final DashExecutionResult third = await shell.execute(
        '!echo',
        interactive: true,
      );

      expect(configure.exitCode, 0);
      expect(first.stdoutText, 'first\n');
      expect(second.stdoutText, 'first\n');
      expect(third.stdoutText, 'first\n');
      expect(shell.historySnapshot(), <String>[
        'echo first',
        'echo first',
        'echo first',
      ]);
    });

    test('supports verbose and xtrace shell options', () async {
      final DashShell shell = DashShell();
      final _BufferedSink stderrSink = _BufferedSink();

      final DashExecutionResult verboseConfigure = await shell.execute(
        'set -v',
      );
      final DashExecutionResult verboseResult = await shell.execute(
        'echo hi',
        interactive: true,
        stderr: stderrSink.sink,
      );
      final String verboseStderr = await stderrSink.closeAndRead();
      final DashExecutionResult xtraceResult = await shell.execute(
        'set -x\necho traced',
      );

      expect(verboseConfigure.exitCode, 0);
      expect(verboseResult.stdoutText, 'hi\n');
      expect(verboseStderr, 'echo hi\n');
      expect(xtraceResult.exitCode, 0);
      expect(xtraceResult.stdoutText, 'traced\n');
      expect(xtraceResult.stderrText, contains('+ echo traced\n'));
    });

    test('respects ignoreeof in the interactive shell', () async {
      final DashShell shell = DashShell();
      final DashExecutionResult configure = await shell.execute(
        'set -o ignoreeof',
      );
      final _BufferedSink firstSink = _BufferedSink();

      for (int index = 0; index < 9; index += 1) {
        expect(shell.handleInteractiveEof(stderr: firstSink.sink), isFalse);
      }
      expect(shell.handleInteractiveEof(stderr: firstSink.sink), isTrue);

      final String firstMessages = await firstSink.closeAndRead();
      expect(
        _nonEmptyLines(firstMessages),
        List<String>.filled(9, 'Use "exit" to leave shell.'),
      );

      await shell.execute('echo reset', interactive: true);
      final _BufferedSink secondSink = _BufferedSink();
      expect(shell.handleInteractiveEof(stderr: secondSink.sink), isFalse);

      expect(configure.exitCode, 0);
      expect(await secondSink.closeAndRead(), 'Use "exit" to leave shell.\n');
    });

    test('uses PS1 and PS2 and detects incomplete interactive input', () async {
      final DashShell shell = DashShell(
        environment: DashEnvironment(
          variables: <String, String>{
            'PS1': r'\u@\h\$ ',
            'PS2': 'cont> ',
            'USER': 'dashuser',
          },
        ),
      );
      try {
        expect(shell.prompt(), contains('dashuser@'));
        expect(shell.prompt(continuation: true), 'cont> ');
        expect(
          shell.isInteractiveInputComplete('if true; then\necho hi'),
          isFalse,
        );
        expect(
          shell.isInteractiveInputComplete('if true; then\necho hi\nfi'),
          isTrue,
        );
      } finally {
        await shell.close();
      }
    });
  });

  group('line editor', () {
    test('supports in-line edits and cursor motion', () {
      final DashLineEditor editor = DashLineEditor();

      editor.insertText('helo');
      editor.moveLeft();
      editor.insertText('l');
      editor.moveToStart();
      editor.insertText('say ');
      editor.moveToEnd();
      editor.deleteBackward();
      editor.insertText('o');

      expect(editor.buffer, 'say hello');
      expect(editor.cursor, 'say hello'.length);
    });

    test('supports readline-style word motion and kill commands', () {
      final DashLineEditor editor = DashLineEditor();

      editor.insertText('say hello world');
      editor.moveWordLeft();
      expect(editor.buffer.substring(editor.cursor), 'world');

      editor.deleteWordForward();
      expect(editor.buffer, 'say hello ');
      expect(editor.cursor, 'say hello '.length);

      editor.deleteWordBackward();
      expect(editor.buffer, 'say ');
      expect(editor.cursor, 'say '.length);

      editor.deleteToStart();
      expect(editor.buffer, isEmpty);
      expect(editor.cursor, 0);

      editor.insertText('alpha beta');
      editor.moveToStart();
      editor.moveWordRight();
      expect(editor.cursor, 'alpha'.length);
      editor.deleteToEnd();
      expect(editor.buffer, 'alpha');
      expect(editor.cursor, 'alpha'.length);
    });

    test('navigates history and restores the current draft', () {
      final DashLineEditor editor = DashLineEditor(
        history: <String>['echo one', 'echo two'],
      );

      editor.insertText('draft');
      editor.previousHistory();
      expect(editor.buffer, 'echo two');

      editor.previousHistory();
      expect(editor.buffer, 'echo one');

      editor.nextHistory();
      expect(editor.buffer, 'echo two');

      editor.nextHistory();
      expect(editor.buffer, 'draft');
      expect(editor.cursor, 'draft'.length);
    });

    test('supports yank and transpose commands', () {
      final DashLineEditor editor = DashLineEditor();

      editor.insertText('hello world');
      editor.deleteWordBackward();
      expect(editor.buffer, 'hello ');

      editor.yank();
      expect(editor.buffer, 'hello world');

      editor.moveToEnd();
      editor.transposeCharacters();
      expect(editor.buffer, 'hello wordl');
    });
  });
}

Future<DashExecutionResult> _runScript(
  String source, {
  Directory? workingDirectory,
  Map<String, String>? variables,
}) async {
  final DashShell shell = DashShell(
    environment: DashEnvironment(
      workingDirectory: workingDirectory,
      variables: <String, String>{
        if (workingDirectory != null) 'HOME': workingDirectory.path,
        ...?variables,
      },
    ),
  );
  try {
    return await shell.execute(source);
  } finally {
    await shell.close();
  }
}

Future<DashExecutionResult> _runScriptWithArgs(
  String source, {
  required String arg0,
  required List<String> positionalParameters,
  Directory? workingDirectory,
  Map<String, String>? variables,
}) async {
  final DashShell shell = DashShell(
    environment: DashEnvironment(
      workingDirectory: workingDirectory,
      variables: <String, String>{
        if (workingDirectory != null) 'HOME': workingDirectory.path,
        ...?variables,
      },
    ),
  );
  try {
    return await shell.execute(
      source,
      arg0: arg0,
      positionalParameters: positionalParameters,
    );
  } finally {
    await shell.close();
  }
}

List<String> _nonEmptyLines(String output) =>
    output.split('\n').where((String line) => line.isNotEmpty).toList();

Future<void> _withTempDir(Future<void> Function(Directory tempDir) body) async {
  final Directory tempDir = await Directory.systemTemp.createTemp('dash_test_');
  try {
    await body(tempDir);
  } finally {
    if (tempDir.existsSync()) {
      await tempDir.delete(recursive: true);
    }
  }
}

Future<T> _eventually<T>(
  Future<T> Function() action,
  bool Function(T value) predicate, {
  Duration timeout = const Duration(seconds: 2),
  Duration interval = const Duration(milliseconds: 25),
}) async {
  final DateTime deadline = DateTime.now().add(timeout);
  late T lastValue;
  while (true) {
    lastValue = await action();
    if (predicate(lastValue)) {
      return lastValue;
    }
    if (DateTime.now().isAfter(deadline)) {
      fail('timed out waiting for expected result');
    }
    await Future<void>.delayed(interval);
  }
}

Future<bool> _commandExists(String name) async {
  final ProcessResult result = await Process.run('sh', <String>[
    r'-c',
    r'command -v "$1" >/dev/null 2>&1',
    'sh',
    name,
  ], runInShell: false);
  return result.exitCode == 0;
}

bool _commandExistsSync(String name) {
  final ProcessResult result = Process.runSync('sh', <String>[
    r'-c',
    r'command -v "$1" >/dev/null 2>&1',
    'sh',
    name,
  ], runInShell: false);
  return result.exitCode == 0;
}

Future<void> _compileGettextCatalog(
  Directory tempDir, {
  required String locale,
  required String domain,
  required String source,
  required String translation,
}) async {
  final Directory localeDir = Directory('${tempDir.path}/$locale/LC_MESSAGES')
    ..createSync(recursive: true);
  final File poFile = File('${tempDir.path}/$domain.po')
    ..writeAsStringSync(
      'msgid ""\n'
      'msgstr ""\n'
      '"Content-Type: text/plain; charset=UTF-8\\n"\n'
      '\n'
      'msgid "$source"\n'
      'msgstr "$translation"\n',
    );
  final ProcessResult result = await Process.run('msgfmt', <String>[
    '-o',
    '${localeDir.path}/$domain.mo',
    poFile.path,
  ], runInShell: false);
  expect(
    result.exitCode,
    0,
    reason: result.stderr.toString().isEmpty
        ? result.stdout.toString()
        : result.stderr.toString(),
  );
}

final class _BufferedSink {
  _BufferedSink() {
    sink = IOSink(_controller.sink);
    _controller.stream.listen(_bytes.add, onDone: () => _done.complete());
  }

  final StreamController<List<int>> _controller = StreamController<List<int>>();
  final BytesBuilder _bytes = BytesBuilder(copy: false);
  final Completer<void> _done = Completer<void>();
  late final IOSink sink;

  Future<String> closeAndRead() async {
    await sink.flush();
    await sink.close();
    await _done.future;
    return utf8.decode(_bytes.takeBytes());
  }
}
