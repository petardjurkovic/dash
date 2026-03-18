import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'ast.dart';
import 'awk.dart';
import 'builtin_registry.dart';
import 'environment.dart';
import 'error.dart';
import 'lexer.dart';
import 'parser.dart';
import 'session_state.dart';
import 'trap_support.dart';

enum DashLoopControl { breakLoop, continueLoop }

final class DashExecutionResult {
  const DashExecutionResult({
    required this.exitCode,
    required this.stdoutBytes,
    required this.stderrBytes,
    this.outputChunks,
    this.shouldExit = false,
    this.shouldReturn = false,
    this.suppressesErrexit = false,
    this.loopControl,
    this.loopControlLevels = 0,
  });

  final int exitCode;
  final List<int> stdoutBytes;
  final List<int> stderrBytes;
  final List<_OutputChunk>? outputChunks;
  final bool shouldExit;
  final bool shouldReturn;
  final bool suppressesErrexit;
  final DashLoopControl? loopControl;
  final int loopControlLevels;

  String get stdoutText => utf8.decode(stdoutBytes);

  String get stderrText => utf8.decode(stderrBytes);

  void writeTo({IOSink? stdout, IOSink? stderr}) {
    for (final _OutputChunk chunk in orderedOutputChunks) {
      switch (chunk.channel) {
        case _OutputChannel.stdout:
          stdout?.add(chunk.bytes);
        case _OutputChannel.stderr:
          stderr?.add(chunk.bytes);
      }
    }
  }

  List<_OutputChunk> get orderedOutputChunks {
    if (outputChunks != null) {
      return outputChunks!;
    }

    final List<_OutputChunk> fallback = <_OutputChunk>[];
    if (stdoutBytes.isNotEmpty) {
      fallback.add(_OutputChunk.stdout(stdoutBytes));
    }
    if (stderrBytes.isNotEmpty) {
      fallback.add(_OutputChunk.stderr(stderrBytes));
    }
    return fallback;
  }

  bool get hasLoopControl => loopControl != null;

  bool get hasPendingControlFlow =>
      shouldExit || shouldReturn || hasLoopControl;

  static DashExecutionResult combine(
    Iterable<DashExecutionResult> results, {
    required int exitCode,
    bool shouldExit = false,
    bool shouldReturn = false,
    bool suppressesErrexit = false,
    DashLoopControl? loopControl,
    int loopControlLevels = 0,
  }) {
    final BytesBuilder stdoutBuilder = BytesBuilder(copy: false);
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    final List<_OutputChunk> chunks = <_OutputChunk>[];

    for (final DashExecutionResult result in results) {
      stdoutBuilder.add(result.stdoutBytes);
      stderrBuilder.add(result.stderrBytes);
      chunks.addAll(result.orderedOutputChunks);
    }

    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: stdoutBuilder.takeBytes(),
      stderrBytes: stderrBuilder.takeBytes(),
      outputChunks: chunks,
      shouldExit: shouldExit,
      shouldReturn: shouldReturn,
      suppressesErrexit: suppressesErrexit,
      loopControl: loopControl,
      loopControlLevels: loopControlLevels,
    );
  }
}

final class DashInterpreter {
  DashInterpreter(
    DashEnvironment environment, {
    int loopDepth = 0,
    int functionDepth = 0,
    int sourceDepth = 0,
    List<int>? initialStdinBytes,
    DashFileDescriptorResource? initialStdinResource,
    IOSink? initialStdoutSink,
    DashFileDescriptorResource? initialStdoutResource,
    String? initialStdoutTargetPath,
    IOSink? initialStderrSink,
    DashFileDescriptorResource? initialStderrResource,
    void Function(List<Process>)? processRegistrar,
    DashSessionState? sessionState,
    BuiltinRegistry? externalBuiltins,
  }) : this._internal(
         environment,
         loopDepth: loopDepth,
         functionDepth: functionDepth,
         sourceDepth: sourceDepth,
         pendingStdinDescriptor: initialStdinResource != null
             ? _RuntimeFileDescriptor.resource(initialStdinResource)
             : _RuntimeFileDescriptor.inputBytes(
                 List<int>.from(initialStdinBytes ?? const <int>[]),
               ),
         defaultStdoutDescriptor:
             initialStdoutSink != null || initialStdoutTargetPath != null
             ? _RuntimeFileDescriptor.sink(
                 initialStdoutSink,
                 targetPath: initialStdoutTargetPath,
               )
             : initialStdoutResource != null
             ? _RuntimeFileDescriptor.resource(initialStdoutResource)
             : _RuntimeFileDescriptor.resource(
                 DashFileDescriptorResource.stdoutStream(),
               ),
         defaultStderrDescriptor: initialStderrSink != null
             ? _RuntimeFileDescriptor.sink(initialStderrSink)
             : initialStderrResource != null
             ? _RuntimeFileDescriptor.resource(initialStderrResource)
             : _RuntimeFileDescriptor.resource(
                 DashFileDescriptorResource.stderrStream(),
               ),
         processRegistrar: processRegistrar,
         sessionState: sessionState ?? DashSessionState(),
         externalBuiltins: externalBuiltins,
       );

  DashInterpreter._internal(
    this.environment, {
    required int loopDepth,
    required int functionDepth,
    required int sourceDepth,
    required _RuntimeFileDescriptor pendingStdinDescriptor,
    required _RuntimeFileDescriptor defaultStdoutDescriptor,
    required _RuntimeFileDescriptor defaultStderrDescriptor,
    void Function(List<Process>)? processRegistrar,
    required DashSessionState sessionState,
    List<String>? callStack,
    this.externalBuiltins,
  }) : _loopDepth = loopDepth,
       _functionDepth = functionDepth,
       _sourceDepth = sourceDepth,
       _pendingStdinDescriptor = pendingStdinDescriptor,
       _defaultStdoutDescriptor = defaultStdoutDescriptor,
       _defaultStderrDescriptor = defaultStderrDescriptor,
       _processRegistrar = processRegistrar,
       _sessionState = sessionState,
       _callStack = List<String>.from(callStack ?? const <String>[]);

  final DashEnvironment environment;
  /// Optional external builtin registry for embedder-provided commands.
  final BuiltinRegistry? externalBuiltins;
  int _loopDepth;
  int _functionDepth;
  int _sourceDepth;
  _RuntimeFileDescriptor _pendingStdinDescriptor;
  final _RuntimeFileDescriptor _defaultStdoutDescriptor;
  final _RuntimeFileDescriptor _defaultStderrDescriptor;
  final void Function(List<Process>)? _processRegistrar;
  final DashSessionState _sessionState;
  final List<String> _callStack;
  final Map<int, _BackgroundJob> _jobs = <int, _BackgroundJob>{};
  final Queue<_PendingJobNotification> _pendingJobNotifications =
      ListQueue<_PendingJobNotification>();
  final Set<String> _activeTrapNames = <String>{};
  _BackgroundJob? _foregroundJob;
  int _nextJobId = 1;
  List<String>? _getoptsTrackedArguments;
  bool _getoptsTrackedExplicitArguments = false;
  int _getoptsCharacterIndex = 1;

  static const List<_ShellOptionDefinition> _shellOptionDefinitions =
      <_ShellOptionDefinition>[
        _ShellOptionDefinition(name: 'allexport', shortName: 'a'),
        _ShellOptionDefinition(name: 'braceexpand', shortName: 'B'),
        _ShellOptionDefinition(name: 'emacs'),
        _ShellOptionDefinition(name: 'errexit', shortName: 'e'),
        _ShellOptionDefinition(name: 'errtrace', shortName: 'E'),
        _ShellOptionDefinition(name: 'functrace', shortName: 'T'),
        _ShellOptionDefinition(name: 'hashall', shortName: 'h'),
        _ShellOptionDefinition(name: 'histexpand', shortName: 'H'),
        _ShellOptionDefinition(name: 'history'),
        _ShellOptionDefinition(name: 'ignoreeof'),
        _ShellOptionDefinition(name: 'interactive-comments'),
        _ShellOptionDefinition(name: 'keyword', shortName: 'k'),
        _ShellOptionDefinition(name: 'monitor', shortName: 'm'),
        _ShellOptionDefinition(name: 'noclobber', shortName: 'C'),
        _ShellOptionDefinition(name: 'noexec', shortName: 'n'),
        _ShellOptionDefinition(name: 'noglob', shortName: 'f'),
        _ShellOptionDefinition(name: 'nolog'),
        _ShellOptionDefinition(name: 'notify', shortName: 'b'),
        _ShellOptionDefinition(name: 'nounset', shortName: 'u'),
        _ShellOptionDefinition(name: 'onecmd', shortName: 't'),
        _ShellOptionDefinition(name: 'physical', shortName: 'P'),
        _ShellOptionDefinition(name: 'pipefail'),
        _ShellOptionDefinition(name: 'posix'),
        _ShellOptionDefinition(name: 'privileged', shortName: 'p'),
        _ShellOptionDefinition(name: 'verbose', shortName: 'v'),
        _ShellOptionDefinition(name: 'vi'),
        _ShellOptionDefinition(name: 'xtrace', shortName: 'x'),
      ];
  static const List<_ShoptOptionDefinition> _shoptOptionDefinitions =
      <_ShoptOptionDefinition>[
        _ShoptOptionDefinition(name: 'dotglob'),
        _ShoptOptionDefinition(name: 'expand_aliases'),
        _ShoptOptionDefinition(name: 'failglob'),
        _ShoptOptionDefinition(name: 'nocaseglob'),
        _ShoptOptionDefinition(name: 'noexpand_translation'),
        _ShoptOptionDefinition(name: 'nullglob'),
        _ShoptOptionDefinition(name: 'sourcepath'),
      ];
  static const Map<String, ProcessSignal> _signalNameMap =
      <String, ProcessSignal>{
        'HUP': ProcessSignal.sighup,
        'INT': ProcessSignal.sigint,
        'QUIT': ProcessSignal.sigquit,
        'KILL': ProcessSignal.sigkill,
        'TERM': ProcessSignal.sigterm,
        'STOP': ProcessSignal.sigstop,
        'TSTP': ProcessSignal.sigtstp,
        'CONT': ProcessSignal.sigcont,
        'TTIN': ProcessSignal.sigttin,
        'TTOU': ProcessSignal.sigttou,
        'USR1': ProcessSignal.sigusr1,
        'USR2': ProcessSignal.sigusr2,
        'WINCH': ProcessSignal.sigwinch,
      };
  static const Map<int, ProcessSignal> _signalNumberMap = <int, ProcessSignal>{
    1: ProcessSignal.sighup,
    2: ProcessSignal.sigint,
    3: ProcessSignal.sigquit,
    9: ProcessSignal.sigkill,
    10: ProcessSignal.sigusr1,
    12: ProcessSignal.sigusr2,
    15: ProcessSignal.sigterm,
    18: ProcessSignal.sigcont,
    19: ProcessSignal.sigstop,
    20: ProcessSignal.sigtstp,
    21: ProcessSignal.sigttin,
    22: ProcessSignal.sigttou,
    28: ProcessSignal.sigwinch,
  };
  static const Set<String> _builtinNames = <String>{
    ':',
    '.',
    '[',
    'alias',
    'bg',
    'break',
    'builtin',
    'caller',
    'cd',
    'command',
    'continue',
    'declare',
    'dirs',
    'disown',
    'echo',
    'enable',
    'env',
    'eval',
    'exec',
    'exit',
    'export',
    'false',
    'fc',
    'fg',
    'getopts',
    'hash',
    'help',
    'history',
    'jobs',
    'kill',
    'let',
    'local',
    'mapfile',
    'popd',
    'printf',
    'pushd',
    'pwd',
    'read',
    'readarray',
    'return',
    'set',
    'shift',
    'shopt',
    'source',
    'suspend',
    'test',
    'times',
    'trap',
    'true',
    'type',
    'ulimit',
    'umask',
    'unalias',
    'unset',
    'wait',
  };
  static const Set<String> _internalToolNames = <String>{
    'awk',
    'curl',
    'grep',
    'sed',
  };
  static const Map<String, String> _builtinHelpSummaries = <String, String>{
    ':': 'return success',
    '.': 'execute commands from a file in the current shell',
    '[': 'evaluate a conditional expression',
    'alias': 'define or display aliases',
    'bg': 'resume a stopped job in the background',
    'break': 'exit from a loop',
    'builtin': 'run a shell builtin directly',
    'caller': 'show the current shell call frame',
    'cd': 'change the current working directory',
    'command': 'run or describe a command',
    'continue': 'continue the next loop iteration',
    'declare': 'declare shell variables and arrays',
    'dirs': 'print or clear the directory stack',
    'echo': 'write arguments to standard output',
    'enable': 'enable or disable shell builtins',
    'env': 'print the current environment',
    'eval': 'concatenate and execute shell words',
    'exec': 'replace the shell or update shell descriptors',
    'exit': 'exit the shell',
    'export': 'mark variables or functions for export',
    'false': 'return a failing status',
    'fc': 'edit or re-execute commands from the history list',
    'fg': 'resume a job in the foreground',
    'getopts': 'parse positional option arguments',
    'hash': 'remember or print resolved command paths',
    'help': 'show builtin usage summaries',
    'history': 'display or manipulate the shell history list',
    'jobs': 'list background jobs',
    'kill': 'send a signal to a pid or jobspec',
    'let': 'evaluate arithmetic expressions',
    'local': 'declare a function-local variable',
    'mapfile': 'read lines into an indexed array',
    'popd': 'pop a directory from the directory stack',
    'printf': 'format and print arguments',
    'pushd': 'push a directory onto the directory stack',
    'pwd': 'print the current working directory',
    'read': 'read a line into variables',
    'readarray': 'read lines into an indexed array',
    'return': 'return from a function or sourced file',
    'set': 'set shell options and positional parameters',
    'shift': 'shift positional parameters',
    'shopt': 'set shell optional behavior',
    'source': 'execute commands from a file in the current shell',
    'test': 'evaluate a conditional expression',
    'times': 'print accumulated shell timing data',
    'trap': 'set shell traps',
    'true': 'return a successful status',
    'type': 'describe how a command name is resolved',
    'unalias': 'remove aliases',
    'ulimit': 'set or report interpreter-managed resource limits',
    'umask': 'set or report the shell file mode creation mask',
    'unset': 'unset variables or functions',
    'wait': 'wait for jobs to finish',
    'disown': 'remove jobs from the shell job table',
    'suspend': 'suspend the shell when job control permits it',
  };
  static const int _fileTypeMask = 0xF000;
  static const int _fifoTypeBits = 0x1000;
  static const int _characterTypeBits = 0x2000;
  static const int _blockTypeBits = 0x6000;
  static const int _socketTypeBits = 0xC000;
  static const int _setUidBit = 0x800;
  static const int _setGidBit = 0x400;
  static const int _stickyBit = 0x200;
  static const int _readPermissionBits = 0x124;
  static const int _writePermissionBits = 0x92;
  static const int _executePermissionBits = 0x49;

  String expandPromptString(String value) => _expandPromptString(value);

  Future<DashExecutionResult> executeProgram(
    Program program, {
    IOSink? stdout,
    IOSink? stderr,
    bool topLevel = false,
    bool respectErrexit = true,
  }) async {
    final _OutputAccumulator output = _OutputAccumulator();
    DashExecutionResult lastResult = const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );

    for (final Statement statement in program.statements) {
      if (environment.shellOptionEnabled('noexec')) {
        break;
      }

      final DashExecutionResult? debugTrapResult = await _runNamedTrap(
        'DEBUG',
        previousExitCode: lastResult.exitCode,
      );
      if (debugTrapResult != null) {
        output.addResult(debugTrapResult);
        if (debugTrapResult.hasPendingControlFlow) {
          return _aggregateResult(output, debugTrapResult);
        }
      }

      try {
        lastResult = await _executeStatement(statement);
      } on DashRuntimeException catch (error) {
        lastResult = DashExecutionResult(
          exitCode: 1,
          stdoutBytes: const <int>[],
          stderrBytes: utf8.encode('dash: ${error.message}\n'),
          shouldExit: true,
        );
      }
      environment.setLastExitCode(lastResult.exitCode);
      output.addResult(lastResult);
      for (final _OutputChunk chunk in lastResult.orderedOutputChunks) {
        switch (chunk.channel) {
          case _OutputChannel.stdout:
            stdout?.add(chunk.bytes);
          case _OutputChannel.stderr:
            stderr?.add(chunk.bytes);
        }
      }

      final DashExecutionResult? errTrapResult = await _maybeRunErrTrap(
        lastResult,
      );
      if (errTrapResult != null) {
        output.addResult(errTrapResult);
        for (final _OutputChunk chunk in errTrapResult.orderedOutputChunks) {
          switch (chunk.channel) {
            case _OutputChannel.stdout:
              stdout?.add(chunk.bytes);
            case _OutputChannel.stderr:
              stderr?.add(chunk.bytes);
          }
        }
        if (errTrapResult.hasPendingControlFlow) {
          lastResult = errTrapResult;
          break;
        }
        environment.setLastExitCode(lastResult.exitCode);
      }

      if (lastResult.hasPendingControlFlow) {
        break;
      }

      if (respectErrexit &&
          environment.shellOptionEnabled('errexit') &&
          lastResult.exitCode != 0 &&
          !lastResult.suppressesErrexit) {
        lastResult = DashExecutionResult(
          exitCode: lastResult.exitCode,
          stdoutBytes: lastResult.stdoutBytes,
          stderrBytes: lastResult.stderrBytes,
          outputChunks: lastResult.orderedOutputChunks,
          shouldExit: true,
        );
        break;
      }

      if (topLevel && environment.shellOptionEnabled('onecmd')) {
        lastResult = DashExecutionResult(
          exitCode: lastResult.exitCode,
          stdoutBytes: lastResult.stdoutBytes,
          stderrBytes: lastResult.stderrBytes,
          outputChunks: lastResult.orderedOutputChunks,
          shouldExit: true,
        );
        break;
      }
    }

    final DashExecutionResult? exitTrapResult = topLevel
        ? await _runNamedTrap('EXIT', previousExitCode: lastResult.exitCode)
        : null;
    if (exitTrapResult != null) {
      output.addResult(exitTrapResult);
      for (final _OutputChunk chunk in exitTrapResult.orderedOutputChunks) {
        switch (chunk.channel) {
          case _OutputChannel.stdout:
            stdout?.add(chunk.bytes);
          case _OutputChannel.stderr:
            stderr?.add(chunk.bytes);
        }
      }
      if (exitTrapResult.shouldExit) {
        lastResult = DashExecutionResult(
          exitCode: exitTrapResult.exitCode,
          stdoutBytes: exitTrapResult.stdoutBytes,
          stderrBytes: exitTrapResult.stderrBytes,
          outputChunks: exitTrapResult.orderedOutputChunks,
          shouldExit: true,
        );
      }
      environment.setLastExitCode(lastResult.exitCode);
    }

    return output.build(
      exitCode: lastResult.exitCode,
      shouldExit: lastResult.shouldExit,
      shouldReturn: lastResult.shouldReturn,
      suppressesErrexit: lastResult.suppressesErrexit,
      loopControl: lastResult.loopControl,
      loopControlLevels: lastResult.loopControlLevels,
    );
  }

  Future<bool> dispatchInteractiveSignal(ProcessSignal signal) async {
    final _BackgroundJob? foregroundJob = _foregroundJob;
    if (foregroundJob == null || foregroundJob.isDone) {
      return false;
    }

    return foregroundJob.sendSignal(signal);
  }

  DashExecutionResult drainJobNotifications() {
    if (_pendingJobNotifications.isEmpty) {
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    final List<String> lines = <String>[];
    while (_pendingJobNotifications.isNotEmpty) {
      final _PendingJobNotification notification = _pendingJobNotifications
          .removeFirst();
      lines.add(_formatJobNotification(notification));
    }

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: const <int>[],
      stderrBytes: utf8.encode('${lines.join('\n')}\n'),
      outputChunks: <_OutputChunk>[
        _OutputChunk.stderr(utf8.encode('${lines.join('\n')}\n')),
      ],
    );
  }

  DashInterpreter _createChildInterpreter({
    DashEnvironment? childEnvironment,
    required _RuntimeFileDescriptor stdinDescriptor,
    _RuntimeFileDescriptor? stdoutDescriptor,
    _RuntimeFileDescriptor? stderrDescriptor,
    void Function(List<Process>)? processRegistrar,
  }) {
    return DashInterpreter._internal(
      childEnvironment ?? _forkEnvironment(),
      loopDepth: 0,
      functionDepth: _functionDepth,
      sourceDepth: _sourceDepth,
      pendingStdinDescriptor: stdinDescriptor,
      defaultStdoutDescriptor: stdoutDescriptor ?? _defaultStdoutDescriptor,
      defaultStderrDescriptor: stderrDescriptor ?? _defaultStderrDescriptor,
      processRegistrar: processRegistrar ?? _processRegistrar,
      sessionState: _sessionState.fork(),
      callStack: _callStack,
    );
  }

  Future<DashExecutionResult> _executeStatement(Statement statement) async {
    return switch (statement) {
      ExtendedTestStatement() => _executeExtendedTestStatement(statement),
      ArithmeticStatement() => _executeArithmeticStatement(statement),
      AndOrStatement() => _executeAndOrStatement(statement),
      NegatedStatement() => _executeNegatedStatement(statement),
      TimedStatement() => _executeTimedStatement(statement),
      GroupStatement() => _executeGroupStatement(statement),
      SubshellStatement() => _executeSubshellStatement(statement),
      BackgroundStatement() => _executeBackgroundStatement(statement),
      PipelineStatement(pipeline: final Pipeline pipeline) => _executePipeline(
        pipeline,
      ),
      FunctionDefinition() => _executeFunctionDefinition(statement),
      IfStatement() => _executeIfStatement(statement),
      ForStatement() => _executeForStatement(statement),
      ArithmeticForStatement() => _executeArithmeticForStatement(statement),
      SelectStatement() => _executeSelectStatement(statement),
      CoprocessStatement() => _executeCoprocessStatement(statement),
      CaseStatement() => _executeCaseStatement(statement),
      UntilStatement() => _executeLoopStatement(
        condition: statement.condition,
        body: statement.body,
        invertCondition: true,
      ),
      WhileStatement() => _executeLoopStatement(
        condition: statement.condition,
        body: statement.body,
        invertCondition: false,
      ),
    };
  }

  Future<DashExecutionResult> _executeFunctionDefinition(
    FunctionDefinition definition,
  ) async {
    environment.defineFunction(definition);
    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  Future<DashExecutionResult> _executeExtendedTestStatement(
    ExtendedTestStatement statement,
  ) async {
    try {
      final _ConditionalEvaluationResult result = await _evaluateConditional(
        statement.source,
      );
      return DashExecutionResult(
        exitCode: result.value ? 0 : 1,
        stdoutBytes: const <int>[],
        stderrBytes: result.stderrBytes,
      );
    } on _ConditionalSyntaxException catch (error) {
      return DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: [[: ${error.message}\n'),
      );
    }
  }

  Future<DashExecutionResult> _executeArithmeticStatement(
    ArithmeticStatement statement,
  ) async {
    try {
      final _ArithmeticEvaluationResult result = await _evaluateArithmetic(
        statement.source,
      );
      return DashExecutionResult(
        exitCode: result.value == 0 ? 1 : 0,
        stdoutBytes: const <int>[],
        stderrBytes: result.stderrBytes,
      );
    } on _ArithmeticSyntaxException catch (error) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: ((: ${error.message}\n'),
      );
    }
  }

  Future<DashExecutionResult> _executeAndOrStatement(
    AndOrStatement statement,
  ) async {
    final _OutputAccumulator output = _OutputAccumulator();
    DashExecutionResult current = await _executeStatement(statement.head);
    output.addResult(current);
    int producerIndex = 0;

    if (current.hasPendingControlFlow) {
      return _aggregateResult(output, current);
    }

    for (int index = 0; index < statement.clauses.length; index += 1) {
      final AndOrClause clause = statement.clauses[index];
      final bool shouldExecute = switch (clause.operator) {
        AndOrOperator.andThen => current.exitCode == 0,
        AndOrOperator.orElse => current.exitCode != 0,
      };

      if (!shouldExecute) {
        continue;
      }

      current = await _executeStatement(clause.statement);
      output.addResult(current);
      producerIndex = index + 1;

      if (current.hasPendingControlFlow) {
        return _aggregateResult(output, current);
      }
    }

    final bool suppressesErrexit =
        current.exitCode != 0 &&
        producerIndex < statement.clauses.length &&
        statement.clauses[producerIndex].operator == AndOrOperator.andThen;

    return output.build(
      exitCode: current.exitCode,
      suppressesErrexit: suppressesErrexit,
    );
  }

  Future<DashExecutionResult> _executeNegatedStatement(
    NegatedStatement statement,
  ) async {
    final DashExecutionResult result = await _executeStatement(
      statement.statement,
    );
    if (result.hasPendingControlFlow) {
      return result;
    }

    return DashExecutionResult(
      exitCode: result.exitCode == 0 ? 1 : 0,
      stdoutBytes: result.stdoutBytes,
      stderrBytes: result.stderrBytes,
      outputChunks: result.orderedOutputChunks,
      suppressesErrexit: true,
    );
  }

  Future<DashExecutionResult> _executeTimedStatement(
    TimedStatement statement,
  ) async {
    final Stopwatch stopwatch = Stopwatch()..start();
    final DashExecutionResult result = await _executeStatement(
      statement.statement,
    );
    stopwatch.stop();

    final String timingText = _formatTimingOutput(
      real: stopwatch.elapsed,
      user: Duration.zero,
      system: Duration.zero,
      posixFormat: statement.posixFormat,
      timeFormat: environment['TIMEFORMAT'],
    );
    final List<int> timingBytes = utf8.encode(timingText);
    final List<_OutputChunk> chunks = <_OutputChunk>[
      ...result.orderedOutputChunks,
      _OutputChunk.stderr(timingBytes),
    ];
    return DashExecutionResult(
      exitCode: result.exitCode,
      stdoutBytes: result.stdoutBytes,
      stderrBytes: <int>[...result.stderrBytes, ...timingBytes],
      outputChunks: chunks,
      shouldExit: result.shouldExit,
      shouldReturn: result.shouldReturn,
      suppressesErrexit: result.suppressesErrexit,
      loopControl: result.loopControl,
      loopControlLevels: result.loopControlLevels,
    );
  }

  Future<DashExecutionResult> _executeGroupStatement(GroupStatement statement) {
    return executeProgram(statement.body);
  }

  Future<DashExecutionResult> _executeSubshellStatement(
    SubshellStatement statement,
  ) async {
    final _RuntimeFileDescriptor inheritedStdinDescriptor =
        _takePendingStdinDescriptor();
    final DashInterpreter childInterpreter = _createChildInterpreter(
      stdinDescriptor: inheritedStdinDescriptor,
    );
    final DashExecutionResult result = await childInterpreter.executeProgram(
      statement.body,
    );

    return DashExecutionResult(
      exitCode: result.exitCode,
      stdoutBytes: result.stdoutBytes,
      stderrBytes: result.stderrBytes,
      outputChunks: result.orderedOutputChunks,
      suppressesErrexit: result.suppressesErrexit,
    );
  }

  Future<DashExecutionResult> _executeBackgroundStatement(
    BackgroundStatement statement,
  ) async {
    final _BackgroundJob job = _BackgroundJob(
      id: _nextJobId,
      command: statement.source.isEmpty ? '<background>' : statement.source,
      onStatusChanged: _handleBackgroundJobStatusChange,
    );
    final DashInterpreter childInterpreter = _createChildInterpreter(
      stdinDescriptor: _RuntimeFileDescriptor.inputBytes(<int>[]),
      processRegistrar: job.registerProcesses,
    );
    final Future<DashExecutionResult> future = childInterpreter.executeProgram(
      Program(<Statement>[statement.statement]),
      topLevel: true,
      respectErrexit: false,
    );
    job.attachResultFuture(future);
    _jobs[job.id] = job;
    _nextJobId += 1;
    unawaited(future);

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
      suppressesErrexit: true,
    );
  }

  Future<DashExecutionResult> _executeIfStatement(IfStatement statement) async {
    final _OutputAccumulator output = _OutputAccumulator();

    for (final IfBranch branch in statement.branches) {
      final DashExecutionResult conditionResult = await executeProgram(
        branch.condition,
        respectErrexit: false,
      );
      output.addResult(conditionResult);

      if (conditionResult.hasPendingControlFlow) {
        return _aggregateResult(output, conditionResult);
      }

      if (conditionResult.exitCode == 0) {
        final DashExecutionResult bodyResult = await executeProgram(
          branch.body,
        );
        output.addResult(bodyResult);
        return _aggregateResult(output, bodyResult);
      }
    }

    if (statement.elseBranch != null) {
      final DashExecutionResult elseResult = await executeProgram(
        statement.elseBranch!,
      );
      output.addResult(elseResult);
      return _aggregateResult(output, elseResult);
    }

    return output.build(exitCode: 0);
  }

  Future<DashExecutionResult> _executeLoopStatement({
    required Program condition,
    required Program body,
    required bool invertCondition,
  }) async {
    final _OutputAccumulator output = _OutputAccumulator();
    final int outerLoopDepth = _loopDepth;
    bool ranBody = false;
    int lastBodyExitCode = 0;

    _loopDepth = outerLoopDepth + 1;
    try {
      while (true) {
        final DashExecutionResult conditionResult = await executeProgram(
          condition,
          respectErrexit: false,
        );
        output.addResult(conditionResult);

        if (conditionResult.hasPendingControlFlow) {
          return _aggregateResult(output, conditionResult);
        }

        final bool shouldRun = invertCondition
            ? conditionResult.exitCode != 0
            : conditionResult.exitCode == 0;
        if (!shouldRun) {
          return output.build(exitCode: ranBody ? lastBodyExitCode : 0);
        }

        final DashExecutionResult bodyResult = await executeProgram(body);
        output.addResult(bodyResult);

        if (bodyResult.shouldExit) {
          return _aggregateResult(output, bodyResult);
        }

        if (bodyResult.hasLoopControl) {
          if (bodyResult.loopControlLevels > 1 && outerLoopDepth > 0) {
            return _aggregateResult(output, _decrementLoopControl(bodyResult));
          }

          if (bodyResult.loopControl == DashLoopControl.breakLoop) {
            return output.build(exitCode: 0);
          }

          ranBody = true;
          lastBodyExitCode = 0;
          continue;
        }

        ranBody = true;
        lastBodyExitCode = bodyResult.exitCode;
      }
    } finally {
      _loopDepth = outerLoopDepth;
    }
  }

  Future<DashExecutionResult> _executeForStatement(
    ForStatement statement,
  ) async {
    final _OutputAccumulator output = _OutputAccumulator();
    final List<String> items = <String>[];

    if (statement.usePositionalParameters) {
      items.addAll(environment.positionalParametersSnapshot());
    } else {
      for (final Word item in statement.items) {
        final _ExpandedWord expanded = await _expandWord(item);
        output.addStderr(expanded.stderrBytes);
        items.addAll(_expandArgumentWord(expanded));
      }
    }

    final int outerLoopDepth = _loopDepth;
    bool ranBody = false;
    int lastBodyExitCode = 0;
    _loopDepth = outerLoopDepth + 1;
    try {
      for (final String item in items) {
        environment.setVariable(statement.variableName, item);
        final DashExecutionResult bodyResult = await executeProgram(
          statement.body,
        );
        output.addResult(bodyResult);

        if (bodyResult.shouldExit) {
          return _aggregateResult(output, bodyResult);
        }

        if (bodyResult.hasLoopControl) {
          if (bodyResult.loopControlLevels > 1 && outerLoopDepth > 0) {
            return _aggregateResult(output, _decrementLoopControl(bodyResult));
          }

          if (bodyResult.loopControl == DashLoopControl.breakLoop) {
            return output.build(exitCode: 0);
          }

          ranBody = true;
          lastBodyExitCode = 0;
          continue;
        }

        ranBody = true;
        lastBodyExitCode = bodyResult.exitCode;
      }

      return output.build(exitCode: ranBody ? lastBodyExitCode : 0);
    } finally {
      _loopDepth = outerLoopDepth;
    }
  }

  Future<DashExecutionResult> _executeArithmeticForStatement(
    ArithmeticForStatement statement,
  ) async {
    final _OutputAccumulator output = _OutputAccumulator();
    final int outerLoopDepth = _loopDepth;
    bool ranBody = false;
    int lastBodyExitCode = 0;

    final DashExecutionResult? initializerResult =
        await _runArithmeticForClause(statement.initializerSource);
    if (initializerResult != null) {
      output.addResult(initializerResult);
      if (initializerResult.exitCode != 0) {
        return _aggregateResult(output, initializerResult);
      }
    }

    _loopDepth = outerLoopDepth + 1;
    try {
      while (true) {
        final DashExecutionResult? conditionResult =
            await _runArithmeticForClause(
              statement.conditionSource,
              useTruthValue: true,
              emptyMeansTrue: true,
            );
        if (conditionResult != null) {
          output.addResult(conditionResult);
          if (conditionResult.exitCode != 0) {
            return output.build(exitCode: ranBody ? lastBodyExitCode : 0);
          }
        }

        final DashExecutionResult bodyResult = await executeProgram(
          statement.body,
        );
        output.addResult(bodyResult);

        if (bodyResult.shouldExit) {
          return _aggregateResult(output, bodyResult);
        }

        if (bodyResult.hasLoopControl) {
          if (bodyResult.loopControlLevels > 1 && outerLoopDepth > 0) {
            return _aggregateResult(output, _decrementLoopControl(bodyResult));
          }

          if (bodyResult.loopControl == DashLoopControl.breakLoop) {
            return output.build(exitCode: 0);
          }

          ranBody = true;
          lastBodyExitCode = 0;
          final DashExecutionResult? updateResult =
              await _runArithmeticForClause(statement.updateSource);
          if (updateResult != null) {
            output.addResult(updateResult);
            if (updateResult.exitCode != 0) {
              return _aggregateResult(output, updateResult);
            }
          }
          continue;
        }

        ranBody = true;
        lastBodyExitCode = bodyResult.exitCode;
        final DashExecutionResult? updateResult = await _runArithmeticForClause(
          statement.updateSource,
        );
        if (updateResult != null) {
          output.addResult(updateResult);
          if (updateResult.exitCode != 0) {
            return _aggregateResult(output, updateResult);
          }
        }
      }
    } finally {
      _loopDepth = outerLoopDepth;
    }
  }

  Future<DashExecutionResult> _executeSelectStatement(
    SelectStatement statement,
  ) async {
    final _OutputAccumulator output = _OutputAccumulator();
    final List<String> items = <String>[];

    if (statement.usePositionalParameters) {
      items.addAll(environment.positionalParametersSnapshot());
    } else {
      for (final Word item in statement.items) {
        final _ExpandedWord expanded = await _expandWord(item);
        output.addStderr(expanded.stderrBytes);
        items.addAll(_expandArgumentWord(expanded));
      }
    }

    final _SelectInputPreparationResult inputPreparation =
        await _prepareSelectInput();
    output.addStderr(inputPreparation.stderrBytes);
    if (inputPreparation.errorResult != null) {
      output.addResult(inputPreparation.errorResult!);
      return _aggregateResult(output, inputPreparation.errorResult!);
    }

    final List<String> queuedLines = List<String>.from(inputPreparation.lines);
    final int outerLoopDepth = _loopDepth;
    bool ranBody = false;
    int lastBodyExitCode = 0;

    _loopDepth = outerLoopDepth + 1;
    try {
      while (true) {
        final String menu = _formatSelectMenu(items);
        final String prompt = environment['PS3'] ?? '#? ';
        if (inputPreparation.interactiveTerminal) {
          if (menu.isNotEmpty) {
            stderr.write(menu);
          }
          stderr.write(prompt);
        } else {
          if (menu.isNotEmpty) {
            output.addStderr(utf8.encode(menu));
          }
          output.addStderr(utf8.encode(prompt));
        }

        final String? reply = queuedLines.isNotEmpty
            ? queuedLines.removeAt(0)
            : inputPreparation.interactiveTerminal
            ? stdin.readLineSync()
            : null;
        if (reply == null) {
          environment.setVariable('REPLY', '');
          return output.build(exitCode: ranBody ? lastBodyExitCode : 1);
        }

        environment.setVariable('REPLY', reply);
        final int? selection = int.tryParse(reply.trim());
        final String selected =
            selection != null && selection > 0 && selection <= items.length
            ? items[selection - 1]
            : '';
        environment.setVariable(statement.variableName, selected);

        final DashExecutionResult bodyResult = await executeProgram(
          statement.body,
        );
        output.addResult(bodyResult);

        if (bodyResult.shouldExit) {
          return _aggregateResult(output, bodyResult);
        }

        if (bodyResult.hasLoopControl) {
          if (bodyResult.loopControlLevels > 1 && outerLoopDepth > 0) {
            return _aggregateResult(output, _decrementLoopControl(bodyResult));
          }

          if (bodyResult.loopControl == DashLoopControl.breakLoop) {
            return output.build(exitCode: 0);
          }

          ranBody = true;
          lastBodyExitCode = 0;
          continue;
        }

        ranBody = true;
        lastBodyExitCode = bodyResult.exitCode;
      }
    } finally {
      _loopDepth = outerLoopDepth;
    }
  }

  Future<DashExecutionResult> _executeCoprocessStatement(
    CoprocessStatement statement,
  ) async {
    final String name = statement.name ?? 'COPROC';
    if (!_isShellVariableName(name)) {
      return _builtinUsageError('coproc', 'not a valid identifier: $name');
    }

    final Directory temporaryDirectory = await Directory.systemTemp.createTemp(
      'dash-coproc-',
    );
    final String stdinPipePath =
        '${temporaryDirectory.path}${Platform.pathSeparator}stdin';
    final String stdoutPipePath =
        '${temporaryDirectory.path}${Platform.pathSeparator}stdout';
    final String? stdinError = await _createNamedPipe(stdinPipePath);
    if (stdinError != null) {
      await temporaryDirectory.delete(recursive: true);
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: coproc: $stdinError\n'),
      );
    }
    await File(stdoutPipePath).writeAsBytes(const <int>[], flush: true);

    if (!_canAllocateManagedFileDescriptors(2)) {
      await temporaryDirectory.delete(recursive: true);
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          'dash: coproc: too many open file descriptors\n',
        ),
      );
    }

    final int readFileDescriptor = environment.allocateFileDescriptor(
      DashFileDescriptorResource.file(
        path: stdoutPipePath,
        displayTarget: stdoutPipePath,
        readable: true,
        writable: false,
      ),
    );
    final int writeFileDescriptor = environment.allocateFileDescriptor(
      DashFileDescriptorResource.file(
        path: stdinPipePath,
        displayTarget: stdinPipePath,
        readable: false,
        writable: true,
      ),
    );

    environment.assignArray(name, <String, String>{
      '0': '$readFileDescriptor',
      '1': '$writeFileDescriptor',
    }, associative: false);
    environment.setVariable('${name}_PID', '', exported: false);

    final _BackgroundJob job = _BackgroundJob(
      id: _nextJobId,
      command: statement.source.isEmpty ? 'coproc $name' : statement.source,
      coprocessName: name,
      coprocessReadFileDescriptor: readFileDescriptor,
      temporaryDirectoryPath: temporaryDirectory.path,
    );
    final DashEnvironment childEnvironment = _forkEnvironment();
    childEnvironment
      ..closeAllocatedFileDescriptor(readFileDescriptor)
      ..closeAllocatedFileDescriptor(writeFileDescriptor)
      ..unsetVariable(name)
      ..unsetVariable('${name}_PID');
    final DashInterpreter childInterpreter = DashInterpreter(
      childEnvironment,
      loopDepth: 0,
      functionDepth: _functionDepth,
      sourceDepth: _sourceDepth,
      initialStdinResource: DashFileDescriptorResource.file(
        path: stdinPipePath,
        displayTarget: stdinPipePath,
        readable: true,
        writable: false,
      ),
      initialStdoutResource: DashFileDescriptorResource.file(
        path: stdoutPipePath,
        displayTarget: stdoutPipePath,
        readable: false,
        writable: true,
      ),
      processRegistrar: (List<Process> processes) {
        job.registerProcesses(processes);
        final int? pid = job.displayPid;
        if (pid != null) {
          environment.setVariable('${name}_PID', '$pid', exported: false);
        }
      },
      sessionState: _sessionState.fork(),
    );
    final Future<DashExecutionResult> future = childInterpreter.executeProgram(
      Program(<Statement>[statement.statement]),
      topLevel: true,
      respectErrexit: false,
    );
    job.attachResultFuture(future);
    _jobs[job.id] = job;
    _nextJobId += 1;
    unawaited(future);

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
      suppressesErrexit: true,
    );
  }

  Future<DashExecutionResult?> _runArithmeticForClause(
    String source, {
    bool useTruthValue = false,
    bool emptyMeansTrue = false,
  }) async {
    if (source.trim().isEmpty) {
      return useTruthValue
          ? DashExecutionResult(
              exitCode: emptyMeansTrue ? 0 : 1,
              stdoutBytes: const <int>[],
              stderrBytes: const <int>[],
            )
          : null;
    }

    try {
      final _ArithmeticEvaluationResult result = await _evaluateArithmetic(
        source,
      );
      return DashExecutionResult(
        exitCode: useTruthValue ? (result.value == 0 ? 1 : 0) : 0,
        stdoutBytes: const <int>[],
        stderrBytes: result.stderrBytes,
      );
    } on _ArithmeticSyntaxException catch (error) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: ((: ${error.message}\n'),
      );
    }
  }

  Future<_SelectInputPreparationResult> _prepareSelectInput() async {
    final _RuntimeFileDescriptor descriptor = _takePendingStdinDescriptor();
    switch (descriptor.kind) {
      case _RuntimeFileDescriptorKind.inputBytes:
        if ((descriptor.inputBytes ?? const <int>[]).isEmpty &&
            stdin.hasTerminal) {
          return const _SelectInputPreparationResult(
            lines: <String>[],
            stderrBytes: <int>[],
            interactiveTerminal: true,
          );
        }
        return _SelectInputPreparationResult(
          lines: _splitInputLines(descriptor.inputBytes ?? const <int>[]),
          stderrBytes: const <int>[],
          interactiveTerminal: false,
        );
      case _RuntimeFileDescriptorKind.closed:
        return const _SelectInputPreparationResult(
          lines: <String>[],
          stderrBytes: <int>[],
          interactiveTerminal: false,
        );
      case _RuntimeFileDescriptorKind.sink:
        return _SelectInputPreparationResult(
          lines: const <String>[],
          stderrBytes: _badFileDescriptorMessage('0'),
          interactiveTerminal: false,
          errorResult: DashExecutionResult(
            exitCode: 1,
            stdoutBytes: const <int>[],
            stderrBytes: _badFileDescriptorMessage('0'),
          ),
        );
      case _RuntimeFileDescriptorKind.virtualPipe:
        final _DescriptorReadResult readResult = await _readDescriptorBytes(
          0,
          descriptor,
        );
        if (readResult case _DescriptorReadFailure(:final stderrBytes)) {
          return _SelectInputPreparationResult(
            lines: const <String>[],
            stderrBytes: stderrBytes,
            interactiveTerminal: false,
            errorResult: DashExecutionResult(
              exitCode: 1,
              stdoutBytes: const <int>[],
              stderrBytes: stderrBytes,
            ),
          );
        }
        return _SelectInputPreparationResult(
          lines: _splitInputLines((readResult as _DescriptorReadSuccess).bytes),
          stderrBytes: const <int>[],
          interactiveTerminal: false,
        );
      case _RuntimeFileDescriptorKind.resource:
        final _DescriptorReadResult readResult = await _readDescriptorBytes(
          0,
          descriptor,
        );
        if (readResult case _DescriptorReadFailure(:final stderrBytes)) {
          return _SelectInputPreparationResult(
            lines: const <String>[],
            stderrBytes: stderrBytes,
            interactiveTerminal: false,
            errorResult: DashExecutionResult(
              exitCode: 1,
              stdoutBytes: const <int>[],
              stderrBytes: stderrBytes,
            ),
          );
        }
        return _SelectInputPreparationResult(
          lines: _splitInputLines((readResult as _DescriptorReadSuccess).bytes),
          stderrBytes: const <int>[],
          interactiveTerminal: false,
        );
    }
  }

  List<String> _splitInputLines(List<int> bytes) {
    if (bytes.isEmpty) {
      return const <String>[];
    }

    final String normalized = utf8
        .decode(bytes)
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    final List<String> lines = normalized.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines;
  }

  String _formatSelectMenu(List<String> items) {
    if (items.isEmpty) {
      return '';
    }

    return <String>[
          for (int index = 0; index < items.length; index += 1)
            '${index + 1}) ${items[index]}',
        ].join('\n') +
        '\n';
  }

  Future<DashExecutionResult> _executeCaseStatement(
    CaseStatement statement,
  ) async {
    final _ExpandedWord subject = await _expandWord(statement.subject);
    final _OutputAccumulator output = _OutputAccumulator();
    output.addStderr(subject.stderrBytes);
    bool fallthroughBody = false;
    DashExecutionResult lastResult = const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );

    for (final CaseClause clause in statement.clauses) {
      if (!fallthroughBody) {
        bool matched = false;
        for (final Word patternWord in clause.patterns) {
          final _ExpandedWord pattern = await _expandWord(patternWord);
          output.addStderr(pattern.stderrBytes);
          if (_matchesCasePattern(subject.value, pattern)) {
            matched = true;
            break;
          }
        }

        if (!matched) {
          continue;
        }
      }

      final DashExecutionResult bodyResult = await executeProgram(clause.body);
      output.addResult(bodyResult);
      lastResult = bodyResult;
      if (bodyResult.hasPendingControlFlow) {
        return _aggregateResult(output, bodyResult);
      }

      switch (clause.terminator) {
        case CaseClauseTerminator.stop:
          return _aggregateResult(output, bodyResult);
        case CaseClauseTerminator.fallthroughBody:
          fallthroughBody = true;
        case CaseClauseTerminator.fallthroughPattern:
          fallthroughBody = false;
      }
    }

    return _aggregateResult(output, lastResult);
  }

  Future<DashExecutionResult> _executePipeline(Pipeline pipeline) async {
    if (pipeline.stages.length == 1) {
      return _executeSinglePipelineStage(pipeline.stages.single);
    }

    if (_isStreamablePipelineCandidate(pipeline)) {
      final List<_PreparedCommand> commands = <_PreparedCommand>[];
      for (final PipelineStage stage in pipeline.stages) {
        commands.add(
          await _prepareCommand((stage as CommandPipelineStage).command),
        );
      }
      assert(_canStreamPipeline(commands));
      return _executeStreamingPipeline(commands);
    }

    final DashExecutionResult? concurrentResult =
        await _maybeExecuteConcurrentPipeline(pipeline.stages);
    if (concurrentResult != null) {
      return concurrentResult;
    }

    return _executeBufferedPipeline(pipeline.stages);
  }

  Future<DashExecutionResult> _executeSinglePipelineStage(
    PipelineStage stage,
  ) async {
    return switch (stage) {
      CommandPipelineStage(command: final SimpleCommand command) =>
        _executePreparedCommand(
          await _prepareCommand(command),
          inheritedStdinDescriptor: _takePendingStdinDescriptor(),
        ),
      StatementPipelineStage(statement: final Statement statement) =>
        _executeStatement(statement),
    };
  }

  Future<_PreparedCommand> _prepareCommand(SimpleCommand command) async {
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    final bool commandPresent = command.hasCommand;
    final Map<String, String> temporaryVariables = <String, String>{};
    final List<String> arguments = <String>[];
    final List<_PreparedArgumentItem> argumentItems = <_PreparedArgumentItem>[];
    final List<_PreparedRedirection> redirections = <_PreparedRedirection>[];
    final List<_PreparedProcessSubstitution> processSubstitutions =
        <_PreparedProcessSubstitution>[];
    int? lastCommandSubstitutionExitCode;
    bool sawCommandWord = false;

    for (final CommandItem item in command.items) {
      switch (item) {
        case Assignment(
          name: final String name,
          subscript: final Word? subscript,
          append: final bool append,
        ):
          if (item.isArrayLiteral) {
            if (commandPresent) {
              if (!sawCommandWord) {
                throw DashRuntimeException(
                  'Array literal assignments cannot precede a command',
                );
              }

              final _ExpandedArrayLiteral expanded = await _expandArrayLiteral(
                item.arrayLiteral!,
                visibleVariables: temporaryVariables,
              );
              stderrBuilder.add(expanded.stderrBytes);
              lastCommandSubstitutionExitCode = expanded.mergeInto(
                lastCommandSubstitutionExitCode,
              );
              processSubstitutions.addAll(expanded.processSubstitutions);
              argumentItems.add(
                _PreparedArrayLiteralArgument(
                  name: name,
                  values: expanded.values,
                  entries: expanded.entries,
                  associative: expanded.associative,
                  append: append,
                ),
              );
              continue;
            } else {
              final _ExpandedArrayLiteral expanded = await _expandArrayLiteral(
                item.arrayLiteral!,
                visibleVariables: temporaryVariables,
              );
              stderrBuilder.add(expanded.stderrBytes);
              lastCommandSubstitutionExitCode = expanded.mergeInto(
                lastCommandSubstitutionExitCode,
              );
              processSubstitutions.addAll(expanded.processSubstitutions);
              _applyArrayLiteralAssignment(name, expanded, append: append);
              continue;
            }
          }

          if (subscript != null && commandPresent) {
            throw DashRuntimeException(
              'Array element assignments cannot precede a command',
            );
          }

          final _ExpandedWord expanded = await _expandWord(
            item.value!,
            visibleVariables: commandPresent ? temporaryVariables : null,
          );
          stderrBuilder.add(expanded.stderrBytes);
          lastCommandSubstitutionExitCode = expanded.mergeInto(
            lastCommandSubstitutionExitCode,
          );
          processSubstitutions.addAll(expanded.processSubstitutions);

          if (commandPresent) {
            temporaryVariables[name] = append
                ? _appendScalarValue(
                    name,
                    expanded.value,
                    temporaryVariables: temporaryVariables,
                  )
                : expanded.value;
          } else {
            await _applyScalarAssignment(
              name,
              expanded.value,
              subscript: subscript,
              append: append,
              visibleVariables: temporaryVariables,
              stderrBuilder: stderrBuilder,
              processSubstitutions: processSubstitutions,
              mergeExitCode: (int? exitCode) {
                lastCommandSubstitutionExitCode =
                    exitCode ?? lastCommandSubstitutionExitCode;
              },
            );
          }
        case Redirection(
          type: final RedirectionType type,
          fileDescriptor: final int? fileDescriptor,
          allocatedFileDescriptorName: final String?
          allocatedFileDescriptorName,
          target: final Word? target,
          hereDocumentBody: final String? hereDocumentBody,
          expandHereDocument: final bool expandHereDocument,
        ):
          final int effectiveFileDescriptor =
              fileDescriptor ?? _defaultFileDescriptorForRedirection(type);

          switch (type) {
            case RedirectionType.hereDocument:
              final List<int> inputBytes;
              if (expandHereDocument) {
                final _ExpandedWord expanded = await _expandWord(
                  DashLexer.parseHereDocumentBody(hereDocumentBody ?? ''),
                  visibleVariables: commandPresent ? temporaryVariables : null,
                );
                stderrBuilder.add(expanded.stderrBytes);
                lastCommandSubstitutionExitCode = expanded.mergeInto(
                  lastCommandSubstitutionExitCode,
                );
                processSubstitutions.addAll(expanded.processSubstitutions);
                inputBytes = utf8.encode(expanded.value);
              } else {
                inputBytes = utf8.encode(hereDocumentBody ?? '');
              }

              redirections.add(
                _PreparedRedirection(
                  type: type,
                  fileDescriptor: effectiveFileDescriptor,
                  displayTarget: target != null && target.isStatic
                      ? target.staticText
                      : 'here-document',
                  allocatedFileDescriptorName: allocatedFileDescriptorName,
                  inputBytes: inputBytes,
                ),
              );
            case RedirectionType.hereString:
              final _ExpandedWord expanded = await _expandWord(
                target!,
                visibleVariables: commandPresent ? temporaryVariables : null,
              );
              stderrBuilder.add(expanded.stderrBytes);
              lastCommandSubstitutionExitCode = expanded.mergeInto(
                lastCommandSubstitutionExitCode,
              );
              processSubstitutions.addAll(expanded.processSubstitutions);
              redirections.add(
                _PreparedRedirection(
                  type: type,
                  fileDescriptor: effectiveFileDescriptor,
                  displayTarget: expanded.value,
                  allocatedFileDescriptorName: allocatedFileDescriptorName,
                  inputBytes: utf8.encode('${expanded.value}\n'),
                ),
              );
            case RedirectionType.readWrite:
            case RedirectionType.duplicateInput:
            case RedirectionType.duplicateOutput:
            case RedirectionType.outputAndError:
            case RedirectionType.appendOutputAndError:
              final _ExpandedWord expanded = await _expandWord(target!);
              stderrBuilder.add(expanded.stderrBytes);
              lastCommandSubstitutionExitCode = expanded.mergeInto(
                lastCommandSubstitutionExitCode,
              );
              processSubstitutions.addAll(expanded.processSubstitutions);
              redirections.add(
                _PreparedRedirection(
                  type: type,
                  fileDescriptor: effectiveFileDescriptor,
                  displayTarget: expanded.value,
                  allocatedFileDescriptorName: allocatedFileDescriptorName,
                  duplicateTarget:
                      type == RedirectionType.duplicateInput ||
                          type == RedirectionType.duplicateOutput
                      ? expanded.value
                      : null,
                  path:
                      type == RedirectionType.readWrite ||
                          type == RedirectionType.outputAndError ||
                          type == RedirectionType.appendOutputAndError
                      ? _resolveRedirectionPath(expanded.value)
                      : null,
                ),
              );
            case RedirectionType.input:
            case RedirectionType.output:
            case RedirectionType.clobberOutput:
            case RedirectionType.append:
              if (type == RedirectionType.input) {
                final _InlineInputProcessSubstitutionResult?
                inlineSubstitution =
                    await _maybeExpandInlineInputProcessSubstitution(
                      target!,
                      visibleVariables: commandPresent
                          ? temporaryVariables
                          : null,
                    );
                if (inlineSubstitution != null) {
                  stderrBuilder.add(inlineSubstitution.stderrBytes);
                  redirections.add(
                    _PreparedRedirection(
                      type: RedirectionType.hereDocument,
                      fileDescriptor: effectiveFileDescriptor,
                      displayTarget: '<(...)',
                      allocatedFileDescriptorName: allocatedFileDescriptorName,
                      inputBytes: inlineSubstitution.stdoutBytes,
                    ),
                  );
                  continue;
                }
              }

              final _ExpandedWord expanded = await _expandWord(target!);
              stderrBuilder.add(expanded.stderrBytes);
              lastCommandSubstitutionExitCode = expanded.mergeInto(
                lastCommandSubstitutionExitCode,
              );
              processSubstitutions.addAll(expanded.processSubstitutions);
              redirections.add(
                _PreparedRedirection(
                  type: type,
                  fileDescriptor: effectiveFileDescriptor,
                  displayTarget: expanded.value,
                  allocatedFileDescriptorName: allocatedFileDescriptorName,
                  path: _resolveRedirectionPath(expanded.value),
                ),
              );
          }
        case Argument(word: final Word word):
          final List<Word> braceExpandedWords = _expandBraceWords(word);
          final List<String> expandedArguments = <String>[];
          for (final Word braceExpandedWord in braceExpandedWords) {
            final _ExpandedWord expanded = await _expandWord(braceExpandedWord);
            stderrBuilder.add(expanded.stderrBytes);
            lastCommandSubstitutionExitCode = expanded.mergeInto(
              lastCommandSubstitutionExitCode,
            );
            processSubstitutions.addAll(expanded.processSubstitutions);
            expandedArguments.addAll(_expandArgumentWord(expanded));
          }
          if (expandedArguments.isEmpty) {
            continue;
          }

          if (!sawCommandWord) {
            arguments.addAll(expandedArguments);
            sawCommandWord = true;
            for (final String value in expandedArguments.skip(1)) {
              argumentItems.add(_PreparedWordArgument(value));
            }
            continue;
          }

          arguments.addAll(expandedArguments);
          for (final String value in expandedArguments) {
            argumentItems.add(_PreparedWordArgument(value));
          }
      }
    }

    if (commandPresent &&
        arguments.isNotEmpty &&
        environment.shellOptionEnabled('xtrace')) {
      stderrBuilder.add(
        utf8.encode(
          '+ ${<String>[...temporaryVariables.entries.map((MapEntry<String, String> entry) => '${entry.key}=${entry.value}'), ...arguments].join(' ')}\n',
        ),
      );
    }

    return _PreparedCommand(
      commandPresent: commandPresent,
      arguments: arguments,
      argumentItems: argumentItems,
      temporaryVariables: temporaryVariables,
      redirections: redirections,
      processSubstitutions: processSubstitutions,
      expansionStderrBytes: stderrBuilder.takeBytes(),
      lastCommandSubstitutionExitCode: lastCommandSubstitutionExitCode,
    );
  }

  String _appendScalarValue(
    String name,
    String value, {
    Map<String, String>? temporaryVariables,
  }) {
    final String current;
    if (temporaryVariables != null && temporaryVariables.containsKey(name)) {
      current = temporaryVariables[name]!;
    } else {
      current = environment[name] ?? '';
    }
    return '$current$value';
  }

  Future<void> _applyScalarAssignment(
    String name,
    String value, {
    required Word? subscript,
    required bool append,
    required Map<String, String>? visibleVariables,
    required BytesBuilder stderrBuilder,
    required List<_PreparedProcessSubstitution> processSubstitutions,
    required void Function(int? exitCode) mergeExitCode,
  }) async {
    if (subscript == null) {
      environment.setVariable(
        name,
        append ? _appendScalarValue(name, value) : value,
      );
      return;
    }

    final _ResolvedArraySubscript resolved = await _resolveAssignmentSubscript(
      name,
      subscript,
      visibleVariables: visibleVariables,
    );
    stderrBuilder.add(resolved.stderrBytes);
    processSubstitutions.addAll(resolved.processSubstitutions);
    mergeExitCode(resolved.lastCommandSubstitutionExitCode);

    final String current =
        environment.arrayElement(name, resolved.subscript) ??
        (resolved.subscript == '0' ? environment[name] : null) ??
        '';
    environment.setArrayElement(
      name,
      resolved.subscript,
      append ? '$current$value' : value,
      associative:
          environment.isAssociativeArray(name) ||
          int.tryParse(resolved.subscript) == null,
    );
  }

  void _applyArrayLiteralAssignment(
    String name,
    _ExpandedArrayLiteral expanded, {
    required bool append,
    bool associativeOverride = false,
    bool local = false,
  }) {
    final _MaterializedArrayAssignment materialized =
        _materializeArrayLiteralAssignment(
          name,
          expanded,
          append: append,
          associativeOverride: associativeOverride,
        );
    if (local) {
      environment.declareLocalArray(
        name,
        values: materialized.values,
        associative: materialized.associative,
        assignValue: true,
      );
      return;
    }

    environment.assignArray(
      name,
      materialized.values,
      associative: materialized.associative,
    );
  }

  _MaterializedArrayAssignment _materializeArrayLiteralAssignment(
    String name,
    _ExpandedArrayLiteral expanded, {
    required bool append,
    bool associativeOverride = false,
  }) {
    final bool associative =
        associativeOverride ||
        environment.isAssociativeArray(name) ||
        expanded.associative;
    final Map<String, String> values = append
        ? _currentArrayValuesForAppend(name)
        : <String, String>{};

    if (associative &&
        expanded.entries.any(
          (_ExpandedArrayLiteralEntry entry) => entry.key == null,
        )) {
      throw const DashRuntimeException(
        'Associative array literals require explicit [key]=value entries',
      );
    }

    int nextIndex = _nextArrayLiteralAppendIndex(values);
    for (final _ExpandedArrayLiteralEntry entry in expanded.entries) {
      if (associative) {
        values[entry.key!] = entry.value;
        continue;
      }

      if (entry.key == null) {
        values['$nextIndex'] = entry.value;
        nextIndex += 1;
        continue;
      }

      final int? explicitIndex = int.tryParse(entry.key!);
      if (explicitIndex == null) {
        throw const DashRuntimeException(
          'Indexed array literals require numeric subscripts',
        );
      }
      values['$explicitIndex'] = entry.value;
      if (explicitIndex >= nextIndex) {
        nextIndex = explicitIndex + 1;
      }
    }

    return _MaterializedArrayAssignment(
      values: values,
      associative: associative,
    );
  }

  Map<String, String> _currentArrayValuesForAppend(String name) {
    if (environment.hasIndexedArray(name)) {
      return <String, String>{...environment.indexedArraysSnapshot()[name]!};
    }

    if (environment.containsVariable(name)) {
      return <String, String>{'0': environment[name] ?? ''};
    }

    return <String, String>{};
  }

  int _nextArrayLiteralAppendIndex(Map<String, String> values) {
    int maxIndex = -1;
    for (final String key in values.keys) {
      final int? numeric = int.tryParse(key);
      if (numeric != null && numeric > maxIndex) {
        maxIndex = numeric;
      }
    }
    return maxIndex + 1;
  }

  Future<_ResolvedArraySubscript> _resolveAssignmentSubscript(
    String name,
    Word subscript, {
    Map<String, String>? visibleVariables,
  }) async {
    if (environment.isAssociativeArray(name)) {
      final _ExpandedWord expanded = await _expandWord(
        subscript,
        visibleVariables: visibleVariables,
      );
      if (expanded.value.isEmpty) {
        throw DashRuntimeException('$name: bad array subscript');
      }
      return _ResolvedArraySubscript(
        subscript: expanded.value,
        processSubstitutions: expanded.processSubstitutions,
        stderrBytes: expanded.stderrBytes,
        lastCommandSubstitutionExitCode:
            expanded.lastCommandSubstitutionExitCode,
      );
    }

    final _ArithmeticEvaluationResult arithmetic = await _evaluateArithmetic(
      _wordToSource(subscript),
      visibleVariables: visibleVariables,
    );
    int index = arithmetic.value;
    if (index < 0) {
      index = (environment.maxIndexedArrayIndex(name) ?? -1) + index + 1;
    }
    if (index < 0) {
      throw DashRuntimeException('$name: bad array subscript');
    }

    return _ResolvedArraySubscript(
      subscript: '$index',
      processSubstitutions: const <_PreparedProcessSubstitution>[],
      stderrBytes: arithmetic.stderrBytes,
      lastCommandSubstitutionExitCode: null,
    );
  }

  Future<_NormalizedParameterName> _normalizeParameterName(
    String name, {
    Map<String, String>? visibleVariables,
  }) async {
    final _VariableReference? reference = _parseVariableReference(name);
    if (reference == null ||
        reference.subscript == null ||
        reference.subscript == '@' ||
        reference.subscript == '*') {
      return _NormalizedParameterName(
        name: name,
        processSubstitutions: const <_PreparedProcessSubstitution>[],
        stderrBytes: const <int>[],
        lastCommandSubstitutionExitCode: null,
      );
    }

    final _ResolvedArraySubscript resolved = await _resolveAssignmentSubscript(
      reference.name,
      DashLexer.parseFragment(reference.subscript!),
      visibleVariables: visibleVariables,
    );
    return _NormalizedParameterName(
      name: '${reference.name}[${resolved.subscript}]',
      processSubstitutions: resolved.processSubstitutions,
      stderrBytes: resolved.stderrBytes,
      lastCommandSubstitutionExitCode: resolved.lastCommandSubstitutionExitCode,
    );
  }

  Future<String> _normalizeArraySubscriptLiteral(
    String name,
    String subscript, {
    required bool associative,
  }) async {
    if (associative) {
      if (subscript.isEmpty) {
        throw DashRuntimeException('$name: bad array subscript');
      }
      return subscript;
    }

    final _ArithmeticEvaluationResult arithmetic = await _evaluateArithmetic(
      subscript,
    );
    int index = arithmetic.value;
    if (index < 0) {
      index = (environment.maxIndexedArrayIndex(name) ?? -1) + index + 1;
    }
    if (index < 0) {
      throw DashRuntimeException('$name: bad array subscript');
    }
    return '$index';
  }

  String _normalizeConcreteVariableReference(String value) {
    final _VariableReference? reference = _parseVariableReference(value);
    if (reference == null ||
        reference.subscript == null ||
        reference.subscript == '@' ||
        reference.subscript == '*' ||
        environment.isAssociativeArray(reference.name)) {
      return value;
    }

    final int? index = int.tryParse(reference.subscript!);
    if (index == null) {
      return value;
    }

    int normalizedIndex = index;
    if (normalizedIndex < 0) {
      normalizedIndex =
          (environment.maxIndexedArrayIndex(reference.name) ?? -1) +
          normalizedIndex +
          1;
    }
    if (normalizedIndex < 0) {
      return value;
    }

    return '${reference.name}[$normalizedIndex]';
  }

  String _wordToSource(Word word) {
    final StringBuffer buffer = StringBuffer();
    for (final WordPart part in word.parts) {
      switch (part) {
        case LiteralPart(text: final String text, quoted: final bool quoted):
          if (quoted) {
            buffer
              ..write('"')
              ..write(
                text
                    .replaceAll(r'\', r'\\')
                    .replaceAll(r'$', r'\$')
                    .replaceAll('"', r'\"'),
              )
              ..write('"');
          } else {
            buffer.write(text);
          }
        case VariablePart(
          name: final String variableName,
          quoted: final bool quoted,
        ):
          if (quoted) {
            buffer
              ..write('"')
              ..write(r'$')
              ..write(variableName)
              ..write('"');
          } else {
            buffer
              ..write(r'$')
              ..write(variableName);
          }
        case ParameterExpansionPart(
          body: final String body,
          quoted: final bool quoted,
        ):
          if (quoted) {
            buffer
              ..write('"')
              ..write(r'${')
              ..write(body)
              ..write('}"');
          } else {
            buffer
              ..write(r'${')
              ..write(body)
              ..write('}');
          }
        case CommandSubstitutionPart(
          source: final String source,
          quoted: final bool quoted,
        ):
          if (quoted) {
            buffer
              ..write('"')
              ..write(r'$(')
              ..write(source)
              ..write(')"');
          } else {
            buffer
              ..write(r'$(')
              ..write(source)
              ..write(')');
          }
        case ArithmeticExpansionPart(
          source: final String source,
          quoted: final bool quoted,
        ):
          if (quoted) {
            buffer
              ..write('"')
              ..write(r'$((')
              ..write(source)
              ..write('))"');
          } else {
            buffer
              ..write(r'$((')
              ..write(source)
              ..write('))');
          }
        case LocaleTranslationPart(source: final String source):
          buffer
            ..write(r'$"')
            ..write(source.replaceAll(r'\', r'\\').replaceAll('"', r'\"'))
            ..write('"');
        case ProcessSubstitutionPart(
          source: final String source,
          kind: final ProcessSubstitutionKind kind,
        ):
          buffer
            ..write(kind == ProcessSubstitutionKind.input ? '<(' : '>(')
            ..write(source)
            ..write(')');
      }
    }
    return buffer.toString();
  }

  Future<DashExecutionResult> _executeBufferedPipeline(
    List<PipelineStage> stages,
  ) async {
    List<int> stdinBytes = const <int>[];
    final _RuntimeFileDescriptor initialStdinDescriptor =
        _takePendingStdinDescriptor();
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    final List<int> exitCodes = <int>[];
    DashExecutionResult result = const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );

    for (int index = 0; index < stages.length; index += 1) {
      final PipelineStage stage = stages[index];
      final _RuntimeFileDescriptor inheritedStdinDescriptor = index == 0
          ? initialStdinDescriptor
          : _RuntimeFileDescriptor.inputBytes(stdinBytes);
      result = await _executePipelineStageInSubshell(
        stage,
        inheritedStdinDescriptor: inheritedStdinDescriptor,
      );
      exitCodes.add(result.exitCode);
      stderrBuilder.add(result.stderrBytes);
      stdinBytes = result.stdoutBytes;
    }

    return DashExecutionResult(
      exitCode: _resolvePipelineExitCode(exitCodes),
      stdoutBytes: result.stdoutBytes,
      stderrBytes: stderrBuilder.takeBytes(),
      shouldExit: result.shouldExit,
      shouldReturn: result.shouldReturn,
      suppressesErrexit: result.suppressesErrexit,
      loopControl: result.loopControl,
      loopControlLevels: result.loopControlLevels,
    );
  }

  Future<DashExecutionResult?> _maybeExecuteConcurrentPipeline(
    List<PipelineStage> stages,
  ) async {
    final List<_VirtualPipe> edges = <_VirtualPipe>[
      for (int index = 0; index < stages.length - 1; index += 1) _VirtualPipe(),
    ];
    final List<List<Process>> stageProcesses = <List<Process>>[
      for (int index = 0; index < stages.length; index += 1) <Process>[],
    ];
    final _RuntimeFileDescriptor initialStdinDescriptor =
        _takePendingStdinDescriptor();
    final List<Future<DashExecutionResult>> futures =
        <Future<DashExecutionResult>>[];

    for (int index = 0; index < stages.length; index += 1) {
      final _RuntimeFileDescriptor inheritedStdinDescriptor = index == 0
          ? initialStdinDescriptor
          : _RuntimeFileDescriptor.virtualPipe(
              edges[index - 1],
              virtualPipeMode: _VirtualPipeMode.reader,
            );
      final _RuntimeFileDescriptor? stdoutDescriptor = index < edges.length
          ? _RuntimeFileDescriptor.virtualPipe(
              edges[index],
              virtualPipeMode: _VirtualPipeMode.writer,
            )
          : null;
      final DashInterpreter childInterpreter = _createChildInterpreter(
        stdinDescriptor: inheritedStdinDescriptor,
        stdoutDescriptor: stdoutDescriptor,
        processRegistrar: (List<Process> processes) {
          stageProcesses[index].addAll(processes);
          _registerStartedProcesses(processes);
        },
      );
      futures.add(
        childInterpreter
            .executeProgram(
              Program(<Statement>[
                _pipelineStageProgramStatement(stages[index]),
              ]),
              topLevel: true,
            )
            .whenComplete(() async {
              if (inheritedStdinDescriptor.kind ==
                  _RuntimeFileDescriptorKind.virtualPipe) {
                await inheritedStdinDescriptor.virtualPipe!.closeReader();
              }
              if (stdoutDescriptor?.kind ==
                  _RuntimeFileDescriptorKind.virtualPipe) {
                await stdoutDescriptor!.virtualPipe!.closeWriter();
              }
              if (index > 0) {
                for (final Process process in stageProcesses[index - 1]) {
                  process.kill();
                }
              }
            }),
      );
    }

    final List<DashExecutionResult> results =
        await Future.wait<DashExecutionResult>(futures);
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    final List<int> exitCodes = <int>[];
    for (final DashExecutionResult result in results) {
      stderrBuilder.add(result.stderrBytes);
      exitCodes.add(result.exitCode);
    }
    final DashExecutionResult lastResult = results.last;
    return DashExecutionResult(
      exitCode: _resolvePipelineExitCode(exitCodes),
      stdoutBytes: lastResult.stdoutBytes,
      stderrBytes: stderrBuilder.takeBytes(),
      outputChunks: lastResult.orderedOutputChunks,
      shouldExit: lastResult.shouldExit,
      shouldReturn: lastResult.shouldReturn,
      suppressesErrexit: lastResult.suppressesErrexit,
      loopControl: lastResult.loopControl,
      loopControlLevels: lastResult.loopControlLevels,
    );
  }

  Future<DashExecutionResult> _executePipelineStageInSubshell(
    PipelineStage stage, {
    required _RuntimeFileDescriptor inheritedStdinDescriptor,
  }) async {
    final DashInterpreter childInterpreter = _createChildInterpreter(
      stdinDescriptor: inheritedStdinDescriptor,
    );
    final DashExecutionResult result = await childInterpreter.executeProgram(
      Program(<Statement>[_pipelineStageProgramStatement(stage)]),
      topLevel: true,
    );
    return DashExecutionResult(
      exitCode: result.exitCode,
      stdoutBytes: result.stdoutBytes,
      stderrBytes: result.stderrBytes,
      outputChunks: result.orderedOutputChunks,
    );
  }

  Statement _pipelineStageProgramStatement(PipelineStage stage) {
    return switch (stage) {
      CommandPipelineStage() => PipelineStatement(
        Pipeline(<PipelineStage>[stage]),
      ),
      StatementPipelineStage(statement: final Statement statement) => statement,
    };
  }

  bool _isStreamablePipelineCandidate(Pipeline pipeline) {
    if (pipeline.stages.length < 2) {
      return false;
    }

    for (int index = 0; index < pipeline.stages.length; index += 1) {
      final PipelineStage stage = pipeline.stages[index];
      if (stage is! CommandPipelineStage) {
        return false;
      }

      final SimpleCommand command = stage.command;
      if (!command.hasCommand) {
        return false;
      }

      final List<Word> arguments = command.arguments;
      if (arguments.isEmpty || !arguments.first.isStatic) {
        return false;
      }

      final String commandName = arguments.first.staticText;
      if (_isBuiltinName(commandName) ||
          environment.functionNamed(commandName) != null ||
          !_commandHasStreamableSyntax(
            command,
            index: index,
            total: pipeline.stages.length,
          )) {
        return false;
      }
    }

    return true;
  }

  bool _commandHasStreamableSyntax(
    SimpleCommand command, {
    required int index,
    required int total,
  }) {
    bool hasInputRedirection = false;
    bool hasOutputRedirection = false;

    for (final Redirection redirection in command.redirections) {
      if (redirection.allocatedFileDescriptorName != null) {
        return false;
      }

      final int effectiveFileDescriptor =
          redirection.fileDescriptor ??
          _defaultFileDescriptorForRedirection(redirection.type);

      switch (redirection.type) {
        case RedirectionType.input:
          if (effectiveFileDescriptor != 0 || index > 0) {
            return false;
          }
          hasInputRedirection = true;
          break;
        case RedirectionType.output:
        case RedirectionType.clobberOutput:
        case RedirectionType.append:
          if (effectiveFileDescriptor != 1 || index < total - 1) {
            return false;
          }
          hasOutputRedirection = true;
          break;
        case RedirectionType.readWrite:
        case RedirectionType.duplicateInput:
        case RedirectionType.duplicateOutput:
        case RedirectionType.outputAndError:
        case RedirectionType.appendOutputAndError:
        case RedirectionType.hereDocument:
        case RedirectionType.hereString:
          return false;
      }
    }

    if (hasInputRedirection && index > 0) {
      return false;
    }

    if (hasOutputRedirection && index < total - 1) {
      return false;
    }

    return true;
  }

  bool _routesExternalCommandOutput(_RuntimeFileDescriptor descriptor) {
    return descriptor.kind == _RuntimeFileDescriptorKind.sink ||
        (descriptor.kind == _RuntimeFileDescriptorKind.virtualPipe &&
            descriptor.virtualPipeMode == _VirtualPipeMode.writer);
  }

  Future<DashExecutionResult> _executePreparedCommand(
    _PreparedCommand command, {
    required _RuntimeFileDescriptor inheritedStdinDescriptor,
  }) async {
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    stderrBuilder.add(command.expansionStderrBytes);

    final _RedirectionApplicationResult redirectionApplication =
        await _applyPreparedRedirections(
          command.redirections,
          inheritedStdinDescriptor: inheritedStdinDescriptor,
        );
    if (redirectionApplication case _RedirectionApplicationFailure()) {
      await _cleanupProcessSubstitutions(command.processSubstitutions);
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: _joinStderr(
          stderrBuilder,
          redirectionApplication.stderrBytes,
        ),
      );
    }

    final _RedirectionApplicationSuccess(
      :Map<int, _RuntimeFileDescriptor> descriptors,
      :_RuntimeFileDescriptor stdinDescriptor,
      :_RuntimeFileDescriptor stdoutDescriptor,
      :_RuntimeFileDescriptor stderrDescriptor,
    ) = redirectionApplication as _RedirectionApplicationSuccess;

    if (!command.commandPresent) {
      final DashExecutionResult baseResult = DashExecutionResult(
        exitCode: command.lastCommandSubstitutionExitCode ?? 0,
        stdoutBytes: const <int>[],
        stderrBytes: stderrBuilder.takeBytes(),
        outputChunks: command.expansionStderrBytes.isEmpty
            ? const <_OutputChunk>[]
            : <_OutputChunk>[_OutputChunk.stderr(command.expansionStderrBytes)],
      );
      final DashExecutionResult substitutionResult =
          await _finalizeProcessSubstitutions(command.processSubstitutions);
      final _OutputAccumulator output = _OutputAccumulator()
        ..addResult(baseResult)
        ..addResult(substitutionResult);
      return output.build(exitCode: baseResult.exitCode);
    }

    final FunctionDefinition? function = environment.functionNamed(
      command.commandName,
    );
    final bool isSpecialBuiltin =
        function == null && _isSpecialBuiltinName(command.commandName);
    DashExecutionResult? builtinResult;
    DashExecutionResult result;
    bool outputAlreadyRouted = false;

    if (function != null) {
      if (command.hasCompoundArgumentAssignments) {
        return _builtinUsageError(
          command.commandName,
          'compound array arguments are only supported for the builtin declare/local',
        );
      }
      final _RuntimeFileDescriptor previousPendingStdinDescriptor =
          _pendingStdinDescriptor;
      _pendingStdinDescriptor = stdinDescriptor;
      try {
        result = await _runFunction(
          function,
          command.commandArguments,
          temporaryVariables: command.temporaryVariables,
        );
      } finally {
        _pendingStdinDescriptor = previousPendingStdinDescriptor;
      }
    } else {
      if (isSpecialBuiltin) {
        command.temporaryVariables.forEach(environment.setVariable);
      }

      if (command.commandName == 'exec') {
        result = await _executeExecBuiltin(
          command.commandArguments,
          stdinDescriptor: stdinDescriptor,
          descriptors: descriptors,
          temporaryVariables: command.temporaryVariables,
        );
      } else {
        builtinResult = await _runBuiltin(
          command.commandName,
          command.commandArguments,
          argumentItems: command.argumentItems,
          stdinDescriptor: stdinDescriptor,
          descriptors: descriptors,
          temporaryVariables: isSpecialBuiltin
              ? const <String, String>{}
              : command.temporaryVariables,
        );

        if (builtinResult != null) {
          result = builtinResult;
        } else if (_isInternalToolName(command.commandName)) {
          result = (await _runInternalTool(
            command.commandName,
            command.commandArguments,
            stdinDescriptor: stdinDescriptor,
          ))!;
        } else if (_routesExternalCommandOutput(stdoutDescriptor) ||
            _routesExternalCommandOutput(stderrDescriptor)) {
          result = await _runExternalCommandRouted(
            command.commandName,
            command.commandArguments,
            stdinDescriptor: stdinDescriptor,
            descriptors: descriptors,
            temporaryVariables: command.temporaryVariables,
            stdoutDescriptor: stdoutDescriptor,
            stderrDescriptor: stderrDescriptor,
          );
          outputAlreadyRouted = true;
        } else {
          result = await _runExternalCommand(
            command.commandName,
            command.commandArguments,
            stdinDescriptor: stdinDescriptor,
            descriptors: descriptors,
            temporaryVariables: command.temporaryVariables,
          );
        }
      }
    }

    final DashExecutionResult baseResult;
    if (outputAlreadyRouted) {
      baseResult = DashExecutionResult(
        exitCode: result.exitCode,
        stdoutBytes: result.stdoutBytes,
        stderrBytes: _joinStderr(stderrBuilder, result.stderrBytes),
        outputChunks: <_OutputChunk>[
          if (command.expansionStderrBytes.isNotEmpty)
            _OutputChunk.stderr(command.expansionStderrBytes),
          ...result.orderedOutputChunks,
        ],
        shouldExit: result.shouldExit,
        shouldReturn: result.shouldReturn,
        suppressesErrexit: result.suppressesErrexit,
        loopControl: result.loopControl,
        loopControlLevels: result.loopControlLevels,
      );
    } else {
      final _OutputRoutingResult routingResult = await _routeCommandOutput(
        outputChunks: result.orderedOutputChunks,
        stdoutDescriptor: stdoutDescriptor,
        stderrDescriptor: stderrDescriptor,
      );
      if (routingResult.failure != null) {
        await _cleanupProcessSubstitutions(command.processSubstitutions);
        return DashExecutionResult(
          exitCode: 1,
          stdoutBytes: const <int>[],
          stderrBytes: _joinStderr(
            stderrBuilder,
            routingResult.failure!.stderrBytes,
          ),
          shouldExit: result.shouldExit,
          shouldReturn: result.shouldReturn,
          suppressesErrexit: result.suppressesErrexit,
          loopControl: result.loopControl,
          loopControlLevels: result.loopControlLevels,
        );
      }

      final List<_OutputChunk> commandOutputChunks = <_OutputChunk>[
        if (command.expansionStderrBytes.isNotEmpty)
          _OutputChunk.stderr(command.expansionStderrBytes),
        ...routingResult.outputChunks,
      ];

      baseResult = DashExecutionResult(
        exitCode: result.exitCode,
        stdoutBytes: routingResult.stdoutBytes,
        stderrBytes: _joinStderr(stderrBuilder, routingResult.stderrBytes),
        outputChunks: commandOutputChunks,
        shouldExit: result.shouldExit,
        shouldReturn: result.shouldReturn,
        suppressesErrexit: result.suppressesErrexit,
        loopControl: result.loopControl,
        loopControlLevels: result.loopControlLevels,
      );
    }
    final DashExecutionResult substitutionResult =
        await _finalizeProcessSubstitutions(command.processSubstitutions);
    final _OutputAccumulator output = _OutputAccumulator()
      ..addResult(baseResult)
      ..addResult(substitutionResult);
    return output.build(
      exitCode: baseResult.exitCode,
      shouldExit: baseResult.shouldExit,
      shouldReturn: baseResult.shouldReturn,
      suppressesErrexit: baseResult.suppressesErrexit,
      loopControl: baseResult.loopControl,
      loopControlLevels: baseResult.loopControlLevels,
    );
  }

  bool _canStreamPipeline(List<_PreparedCommand> commands) {
    if (commands.length < 2) {
      return false;
    }

    for (int index = 0; index < commands.length; index += 1) {
      final _PreparedCommand command = commands[index];
      if (!command.commandPresent ||
          _isBuiltinName(command.commandName) ||
          _isInternalToolName(command.commandName) ||
          environment.functionNamed(command.commandName) != null ||
          command.hasNonStreamableRedirections) {
        return false;
      }

      if (command.hasInputRedirections && index > 0) {
        return false;
      }

      if (command.hasOutputRedirections && index < commands.length - 1) {
        return false;
      }
    }

    return true;
  }

  Future<DashExecutionResult> _executeStreamingPipeline(
    List<_PreparedCommand> commands,
  ) async {
    return _measureChildTime(() async {
      final List<_PreparedProcessSubstitution> processSubstitutions = commands
          .expand(
            (final _PreparedCommand command) => command.processSubstitutions,
          )
          .toList(growable: false);
      final _RuntimeFileDescriptor initialStdinDescriptor =
          _takePendingStdinDescriptor();
      final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
      for (final _PreparedCommand command in commands) {
        stderrBuilder.add(command.expansionStderrBytes);
      }

      final _RedirectionValidationResult validation =
          await _validateStreamablePipelineRedirections(commands);
      if (validation case _RedirectionValidationFailure(:final stderrBytes)) {
        await _cleanupProcessSubstitutions(processSubstitutions);
        return DashExecutionResult(
          exitCode: 1,
          stdoutBytes: const <int>[],
          stderrBytes: _joinStderr(stderrBuilder, stderrBytes),
        );
      }

      final List<Process> processes = <Process>[];
      try {
        for (final _PreparedCommand command in commands) {
          processes.add(
            await _startProcess(
              command.commandName,
              command.commandArguments,
              temporaryVariables: command.temporaryVariables,
            ),
          );
        }
        _registerStartedProcesses(processes);
      } on ProcessException catch (error) {
        for (final Process process in processes) {
          process.kill();
        }
        await _cleanupProcessSubstitutions(processSubstitutions);

        return DashExecutionResult(
          exitCode: 127,
          stdoutBytes: const <int>[],
          stderrBytes: _joinStderr(
            stderrBuilder,
            utf8.encode('dash: command not found: ${error.executable}\n'),
          ),
        );
      }

      final List<Future<void>> pipeFutures = <Future<void>>[];
      final List<Future<List<int>>> stderrFutures = processes
          .map((Process process) => _readStream(process.stderr))
          .toList(growable: false);

      final _PreparedCommand firstCommand = commands.first;
      final _PreparedRedirection? firstInput =
          firstCommand.lastInputRedirection;
      if (firstInput != null) {
        pipeFutures.add(
          _ignorePipeErrors(
            File(firstInput.path!).openRead().pipe(processes.first.stdin),
          ),
        );
      } else {
        pipeFutures.add(
          _ignorePipeErrors(
            _pipeDescriptorToSink(
              initialStdinDescriptor,
              processes.first.stdin,
            ),
          ),
        );
      }

      for (int index = 0; index < processes.length - 1; index += 1) {
        pipeFutures.add(
          _ignorePipeErrors(
            processes[index].stdout.pipe(processes[index + 1].stdin),
          ),
        );
      }

      final _PreparedCommand lastCommand = commands.last;
      Future<List<int>> stdoutFuture;
      if (lastCommand.outputRedirections.isEmpty) {
        if (_routesExternalCommandOutput(_defaultStdoutDescriptor)) {
          pipeFutures.add(
            _ignorePipeErrors(
              (() async {
                await _streamProcessToDescriptor(
                  stream: processes.last.stdout,
                  descriptor: _defaultStdoutDescriptor,
                  fileDescriptor: 1,
                  stdoutBuilder: BytesBuilder(copy: false),
                  stderrBuilder: BytesBuilder(copy: false),
                  routedChunks: <_OutputChunk>[],
                  onSinkError: () {
                    for (final Process process in processes) {
                      process.kill();
                    }
                  },
                );
              })(),
            ),
          );
          stdoutFuture = Future<List<int>>.value(const <int>[]);
        } else {
          stdoutFuture = _readStream(processes.last.stdout);
        }
      } else {
        final IOSink sink = File(
          lastCommand.outputRedirections.last.path!,
        ).openWrite(mode: lastCommand.outputRedirections.last.fileMode);
        pipeFutures.add(_ignorePipeErrors(processes.last.stdout.pipe(sink)));
        stdoutFuture = Future<List<int>>.value(const <int>[]);
      }

      final List<int> exitCodes = await Future.wait<int>(
        processes.map((Process process) => process.exitCode),
      );
      final List<List<int>> stderrChunks = await Future.wait<List<int>>(
        stderrFutures,
      );
      final List<int> stdoutBytes = await stdoutFuture;
      await Future.wait<void>(pipeFutures);

      for (final List<int> chunk in stderrChunks) {
        stderrBuilder.add(chunk);
      }

      final DashExecutionResult baseResult = DashExecutionResult(
        exitCode: _resolvePipelineExitCode(exitCodes),
        stdoutBytes: stdoutBytes,
        stderrBytes: stderrBuilder.takeBytes(),
      );
      final DashExecutionResult substitutionResult =
          await _finalizeProcessSubstitutions(processSubstitutions);
      final _OutputAccumulator output = _OutputAccumulator()
        ..addResult(baseResult)
        ..addResult(substitutionResult);
      return output.build(exitCode: baseResult.exitCode);
    });
  }

  Future<DashExecutionResult?> _runBuiltin(
    String name,
    List<String> arguments, {
    required List<_PreparedArgumentItem> argumentItems,
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
    required Map<String, String> temporaryVariables,
  }) async {
    return _measureShellTime(() async {
      // Check external builtins first.
      final ExternalBuiltinHandler? externalHandler =
          externalBuiltins?.lookup(name);
      if (externalHandler != null) {
        final DashExecutionResult? externalResult =
            await externalHandler(name, arguments);
        if (externalResult != null) return externalResult;
      }

      switch (name) {
        case ':':
          return const DashExecutionResult(
            exitCode: 0,
            stdoutBytes: <int>[],
            stderrBytes: <int>[],
          );
        case '.':
        case 'source':
          return _builtinSource(arguments);
        case '[':
          return _builtinTest(arguments, bracketed: true);
        case 'alias':
          return _builtinAlias(arguments);
        case 'break':
          return _builtinLoopControl(
            'break',
            DashLoopControl.breakLoop,
            arguments,
          );
        case 'builtin':
          return _builtinBuiltin(
            arguments,
            stdinDescriptor: stdinDescriptor,
            descriptors: descriptors,
            temporaryVariables: temporaryVariables,
          );
        case 'cd':
          return _builtinCd(arguments);
        case 'command':
          return _builtinCommand(
            arguments,
            stdinDescriptor: stdinDescriptor,
            descriptors: descriptors,
            temporaryVariables: temporaryVariables,
          );
        case 'continue':
          return _builtinLoopControl(
            'continue',
            DashLoopControl.continueLoop,
            arguments,
          );
        case 'declare':
          return _builtinDeclare(argumentItems);
        case 'echo':
          return _builtinEcho(arguments);
        case 'enable':
          return _builtinEnable(arguments);
        case 'env':
          return _builtinEnv(temporaryVariables);
        case 'eval':
          return _builtinEval(arguments);
        case 'exec':
          return null;
        case 'export':
          return _builtinExport(arguments);
        case 'exit':
          return _builtinExit(arguments);
        case 'false':
          return const DashExecutionResult(
            exitCode: 1,
            stdoutBytes: <int>[],
            stderrBytes: <int>[],
          );
        case 'fc':
          return _builtinFc(arguments);
        case 'history':
          return _builtinHistory(arguments);
        case 'local':
          return _builtinLocal(argumentItems);
        case 'printf':
          return _builtinPrintf(arguments);
        case 'pwd':
          return _builtinPwd();
        case 'read':
          return _builtinRead(
            arguments,
            stdinDescriptor: stdinDescriptor,
            descriptors: descriptors,
          );
        case 'return':
          return _builtinReturn(arguments);
        case 'set':
          return _builtinSet(arguments);
        case 'shift':
          return _builtinShift(arguments);
        case 'jobs':
          return _builtinJobs(arguments);
        case 'let':
          return _builtinLet(arguments);
        case 'wait':
          return _builtinWait(arguments);
        case 'fg':
          return _builtinFg(arguments);
        case 'bg':
          return _builtinBg(arguments);
        case 'caller':
          return _builtinCaller(arguments);
        case 'disown':
          return _builtinDisown(arguments);
        case 'test':
          return _builtinTest(arguments);
        case 'trap':
          return _builtinTrap(arguments);
        case 'dirs':
          return _builtinDirs(arguments);
        case 'getopts':
          return _builtinGetopts(arguments);
        case 'hash':
          return _builtinHash(arguments);
        case 'help':
          return _builtinHelp(arguments);
        case 'kill':
          return _builtinKill(arguments);
        case 'popd':
          return _builtinPopd(arguments);
        case 'pushd':
          return _builtinPushd(arguments);
        case 'times':
          return _builtinTimes(arguments);
        case 'true':
          return const DashExecutionResult(
            exitCode: 0,
            stdoutBytes: <int>[],
            stderrBytes: <int>[],
          );
        case 'mapfile':
        case 'readarray':
          return _builtinMapfile(
            arguments,
            stdinDescriptor: stdinDescriptor,
            descriptors: descriptors,
          );
        case 'shopt':
          return _builtinShopt(arguments);
        case 'type':
          return _builtinType(arguments);
        case 'unalias':
          return _builtinUnalias(arguments);
        case 'ulimit':
          return _builtinUlimit(arguments);
        case 'umask':
          return _builtinUmask(arguments);
        case 'unset':
          return _builtinUnset(arguments);
        case 'suspend':
          return _builtinSuspend(arguments);
        default:
          return null;
      }
    });
  }

  Future<DashExecutionResult?> _runInternalTool(
    String name,
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
  }) async {
    return _measureShellTime(() async {
      switch (name) {
        case 'awk':
          return _runInternalAwk(arguments, stdinDescriptor: stdinDescriptor);
        case 'curl':
          return _runInternalCurl(arguments, stdinDescriptor: stdinDescriptor);
        case 'grep':
          return _runInternalGrep(arguments, stdinDescriptor: stdinDescriptor);
        case 'sed':
          return _runInternalSed(arguments, stdinDescriptor: stdinDescriptor);
        default:
          return null;
      }
    });
  }

  Future<DashExecutionResult> _runInternalAwk(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
  }) async {
    final _AwkParseResult parsed = await _parseAwkOptions(arguments);
    if (parsed case _AwkParseFailure(:final result)) {
      return result;
    }

    final _AwkOptions options = (parsed as _AwkParseSuccess).options;
    final DashAwkProgram program;
    try {
      program = parseDashAwkProgram(options.programSource);
    } on DashAwkParseException catch (error) {
      return DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('awk: ${error.message}\n'),
      );
    }

    final _DescriptorReadResult stdinReadResult = await _readDescriptorBytes(
      0,
      stdinDescriptor,
    );
    final String stdinContent;
    final String? stdinReadError;
    switch (stdinReadResult) {
      case _DescriptorReadSuccess(:final bytes):
        stdinContent = utf8.decode(bytes, allowMalformed: true);
        stdinReadError = null;
      case _DescriptorReadFailure(:final stderrBytes):
        stdinContent = '';
        stdinReadError = utf8.decode(stderrBytes, allowMalformed: true);
    }

    try {
      final DashAwkExecutionResult execution = executeDashAwkProgram(
        program,
        stdinContent: stdinContent,
        stdinReadError: stdinReadError,
        initialAssignments: options.initialAssignments,
        argv: options.argv,
        commandName: 'awk',
        workingDirectory: environment.workingDirectory.path,
        processEnvironment: environment.buildProcessEnvironment(),
      );
      return DashExecutionResult(
        exitCode: execution.exitCode,
        stdoutBytes: execution.stdoutBytes,
        stderrBytes: execution.stderrBytes,
      );
    } on DashAwkRuntimeException catch (error) {
      return DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('awk: ${error.message}\n'),
      );
    }
  }

  Future<_AwkParseResult> _parseAwkOptions(List<String> arguments) async {
    final List<String> scriptSources = <String>[];
    final List<String> operands = <String>[];
    final List<MapEntry<String, String>> initialAssignments =
        <MapEntry<String, String>>[];
    int index = 0;

    String? consumeOptionValue(String argument, int optionIndex) {
      if (optionIndex + 1 < argument.length) {
        return argument.substring(optionIndex + 1);
      }
      if (index + 1 >= arguments.length) {
        return null;
      }
      index += 1;
      return arguments[index];
    }

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (
        int optionIndex = 1;
        optionIndex < argument.length;
        optionIndex += 1
      ) {
        final String option = argument[optionIndex];
        switch (option) {
          case 'F':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _awkUsageError('option requires an argument -- F');
            }
            initialAssignments.add(MapEntry<String, String>('FS', value));
            optionIndex = argument.length;
          case 'f':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _awkUsageError('option requires an argument -- f');
            }
            final File file = File(environment.resolvePath(value));
            if (!await file.exists()) {
              return _AwkParseFailure(
                DashExecutionResult(
                  exitCode: 2,
                  stdoutBytes: const <int>[],
                  stderrBytes: utf8.encode(
                    'awk: cannot open $value: No such file or directory\n',
                  ),
                ),
              );
            }
            try {
              scriptSources.add(
                await file.readAsString(
                  encoding: const Utf8Codec(allowMalformed: true),
                ),
              );
            } on FileSystemException catch (error) {
              return _AwkParseFailure(
                DashExecutionResult(
                  exitCode: 2,
                  stdoutBytes: const <int>[],
                  stderrBytes: utf8.encode(
                    'awk: cannot open $value: ${_fileErrorMessage(error)}\n',
                  ),
                ),
              );
            }
            optionIndex = argument.length;
          case 'v':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _awkUsageError('option requires an argument -- v');
            }
            final int separatorIndex = value.indexOf('=');
            if (separatorIndex <= 0) {
              return _awkUsageError('invalid -v assignment: $value');
            }
            final String name = value.substring(0, separatorIndex);
            if (!_isAwkVariableName(name)) {
              return _awkUsageError('invalid variable name in -v: $name');
            }
            initialAssignments.add(
              MapEntry<String, String>(
                name,
                value.substring(separatorIndex + 1),
              ),
            );
            optionIndex = argument.length;
          default:
            return _awkUsageError('unsupported option: -$option');
        }
      }
      index += 1;
    }

    if (scriptSources.isEmpty) {
      if (index >= arguments.length) {
        return _awkUsageError('program required');
      }
      scriptSources.add(arguments[index]);
      index += 1;
    }

    operands.addAll(arguments.sublist(index));
    return _AwkParseSuccess(
      _AwkOptions(
        programSource: scriptSources.join('\n'),
        argv: <String>['awk', ...operands],
        initialAssignments: initialAssignments,
      ),
    );
  }

  _AwkParseFailure _awkUsageError(String message) {
    return _AwkParseFailure(
      DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('awk: $message\n'),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // curl — internal HTTP client tool
  // ---------------------------------------------------------------------------

  Future<DashExecutionResult> _runInternalCurl(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
  }) async {
    // Parse options
    String method = 'GET';
    final headers = <String, String>{};
    String? body;
    String? outputPath;
    bool silent = false;
    bool showHeaders = false;
    bool jsonMode = false;
    String? url;

    int i = 0;
    while (i < arguments.length) {
      final arg = arguments[i];
      switch (arg) {
        case '-X':
        case '--request':
          i += 1;
          if (i >= arguments.length) {
            return DashExecutionResult(
              exitCode: 2,
              stdoutBytes: const <int>[],
              stderrBytes: utf8.encode('curl: option $arg requires a value\n'),
            );
          }
          method = arguments[i].toUpperCase();
        case '-H':
        case '--header':
          i += 1;
          if (i >= arguments.length) {
            return DashExecutionResult(
              exitCode: 2,
              stdoutBytes: const <int>[],
              stderrBytes: utf8.encode('curl: option $arg requires a value\n'),
            );
          }
          final header = arguments[i];
          final colonIndex = header.indexOf(':');
          if (colonIndex > 0) {
            final key = header.substring(0, colonIndex).trim();
            final value = header.substring(colonIndex + 1).trim();
            headers[key] = value;
          }
        case '-d':
        case '--data':
        case '--data-raw':
          i += 1;
          if (i >= arguments.length) {
            return DashExecutionResult(
              exitCode: 2,
              stdoutBytes: const <int>[],
              stderrBytes: utf8.encode('curl: option $arg requires a value\n'),
            );
          }
          body = arguments[i];
          if (method == 'GET') method = 'POST';
        case '-o':
        case '--output':
          i += 1;
          if (i >= arguments.length) {
            return DashExecutionResult(
              exitCode: 2,
              stdoutBytes: const <int>[],
              stderrBytes: utf8.encode('curl: option $arg requires a value\n'),
            );
          }
          outputPath = arguments[i];
        case '-s':
        case '--silent':
          silent = true;
        case '-i':
        case '--include':
          showHeaders = true;
        case '--json':
          jsonMode = true;
          headers['Content-Type'] = 'application/json';
          headers['Accept'] = 'application/json';
        case '-L':
        case '--location':
          // Follow redirects — HttpClient does this by default.
          break;
        default:
          if (arg.startsWith('-')) {
            // Unknown option — ignore silently like real curl does for many.
            break;
          }
          url = arg;
      }
      i += 1;
    }

    if (url == null) {
      return DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('curl: no URL specified\n'),
      );
    }

    // If body comes from stdin (curl -d @-)
    if (body == '@-') {
      final stdinResult = await _readDescriptorBytes(0, stdinDescriptor);
      switch (stdinResult) {
        case _DescriptorReadSuccess(:final bytes):
          body = utf8.decode(bytes, allowMalformed: true);
        case _DescriptorReadFailure():
          body = '';
      }
    }

    try {
      final uri = Uri.parse(url);
      final client = HttpClient();
      try {
        final request = await client.openUrl(method, uri);

        // Set headers
        for (final entry in headers.entries) {
          request.headers.set(entry.key, entry.value);
        }

        // Write body
        if (body != null) {
          request.headers.contentLength = utf8.encode(body).length;
          request.write(body);
        }

        final response = await request.close();
        final responseBytes = await response.fold<List<int>>(
          <int>[],
          (List<int> previous, List<int> element) => previous..addAll(element),
        );

        final outputBuffer = <int>[];

        // Include headers if -i was specified
        if (showHeaders) {
          outputBuffer.addAll(utf8.encode(
            'HTTP/1.1 '
            '${response.statusCode} ${response.reasonPhrase}\n',
          ));
          response.headers.forEach((String name, List<String> values) {
            for (final value in values) {
              outputBuffer.addAll(utf8.encode('$name: $value\n'));
            }
          });
          outputBuffer.addAll(utf8.encode('\n'));
        }

        // Pretty-print JSON if --json flag was used
        if (jsonMode) {
          try {
            final decoded = jsonDecode(utf8.decode(responseBytes));
            final encoder = const JsonEncoder.withIndent('  ');
            outputBuffer.addAll(utf8.encode('${encoder.convert(decoded)}\n'));
          } on FormatException {
            outputBuffer.addAll(responseBytes);
          }
        } else {
          outputBuffer.addAll(responseBytes);
        }

        // Write to file if -o was specified
        if (outputPath != null) {
          final resolvedPath = environment.resolvePath(outputPath);
          File(resolvedPath).writeAsBytesSync(outputBuffer);
          return DashExecutionResult(
            exitCode: response.statusCode >= 400 ? 22 : 0,
            stdoutBytes: const <int>[],
            stderrBytes: silent
                ? const <int>[]
                : utf8.encode(
                    '  % Total    % Received\n'
                    '  ${responseBytes.length}     ${responseBytes.length}\n',
                  ),
          );
        }

        return DashExecutionResult(
          exitCode: response.statusCode >= 400 ? 22 : 0,
          stdoutBytes: outputBuffer,
          stderrBytes: const <int>[],
        );
      } finally {
        client.close();
      }
    } on SocketException catch (e) {
      return DashExecutionResult(
        exitCode: 7,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          'curl: (7) Failed to connect: ${e.message}\n',
        ),
      );
    } on HttpException catch (e) {
      return DashExecutionResult(
        exitCode: 56,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          'curl: (56) Failure receiving data: ${e.message}\n',
        ),
      );
    } on FormatException catch (e) {
      return DashExecutionResult(
        exitCode: 3,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          'curl: (3) URL malformed: ${e.message}\n',
        ),
      );
    } on Exception catch (e) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('curl: $e\n'),
      );
    }
  }

  Future<DashExecutionResult> _runInternalGrep(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
  }) async {
    final _GrepParseResult parsed = await _parseGrepOptions(arguments);
    if (parsed case _GrepParseFailure(:final result)) {
      return result;
    }

    final _GrepOptions options = (parsed as _GrepParseSuccess).options;
    final _GrepMatcher matcher;
    try {
      matcher = _buildGrepMatcher(options);
    } on FormatException catch (error) {
      return DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          'grep: invalid regular expression: ${error.message}\n',
        ),
      );
    }

    final List<_GrepInputSource> inputs = await _resolveGrepInputs(options);
    final bool showFileName =
        options.withFileName ||
        (!options.noFileName && (inputs.length > 1 || options.recursive));
    final BytesBuilder stdoutBuilder = BytesBuilder(copy: false);
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    bool sawMatch = false;
    bool sawHardError = false;
    int softErrorCount = 0;

    for (final _GrepInputSource input in inputs) {
      final _GrepSourceResult result = await _runGrepOverSource(
        input,
        matcher: matcher,
        options: options,
        stdinDescriptor: stdinDescriptor,
        showFileName: showFileName,
      );
      if (result case _GrepSourceFailure(:final stderrBytes, :final exitCode)) {
        if (exitCode >= 2) {
          sawHardError = true;
        } else {
          softErrorCount += 1;
        }
        stderrBuilder.add(stderrBytes);
        continue;
      }

      final _GrepSourceSuccess success = result as _GrepSourceSuccess;
      sawMatch = sawMatch || success.matched;
      stdoutBuilder.add(success.stdoutBytes);
      if (options.quiet &&
          success.matched &&
          !sawHardError &&
          softErrorCount == 0) {
        return const DashExecutionResult(
          exitCode: 0,
          stdoutBytes: <int>[],
          stderrBytes: <int>[],
        );
      }
    }

    return DashExecutionResult(
      exitCode: sawHardError
          ? 2
          : (softErrorCount > 0 && inputs.length > 1)
          ? 2
          : (sawMatch ? 0 : (softErrorCount > 0 ? 1 : 1)),
      stdoutBytes: stdoutBuilder.takeBytes(),
      stderrBytes: stderrBuilder.takeBytes(),
    );
  }

  Future<_GrepSourceResult> _runGrepOverSource(
    _GrepInputSource input, {
    required _GrepMatcher matcher,
    required _GrepOptions options,
    required _RuntimeFileDescriptor stdinDescriptor,
    required bool showFileName,
  }) async {
    if (input.errorMessage != null) {
      return _GrepSourceFailure(
        options.noMessages ? const <int>[] : utf8.encode(input.errorMessage!),
      );
    }

    final _GrepLoadedSourceResult loaded = await _loadGrepSource(
      input,
      options: options,
      stdinDescriptor: stdinDescriptor,
    );
    if (loaded case _GrepLoadedSourceFailure(:final stderrBytes, :final exitCode)) {
      return _GrepSourceFailure(stderrBytes, exitCode: exitCode);
    }

    return _processGrepLoadedSource(
      input,
      loaded: (loaded as _GrepLoadedSourceSuccess).source,
      matcher: matcher,
      options: options,
      showFileName: showFileName,
    );
  }

  String _formatGrepOutputLine(
    String line, {
    String? fileName,
    int? lineNumber,
    int? byteOffset,
    String separator = ':',
    String? fileNameSeparator,
    String terminator = '\n',
  }) {
    final StringBuffer buffer = StringBuffer();
    bool wrotePrefix = false;
    if (fileName != null) {
      buffer.write(fileName);
      wrotePrefix = true;
    }
    if (lineNumber != null) {
      if (wrotePrefix) {
        buffer.write(fileNameSeparator ?? separator);
      }
      buffer.write(lineNumber);
      wrotePrefix = true;
    }
    if (byteOffset != null) {
      if (wrotePrefix) {
        buffer.write(separator);
      }
      buffer.write(byteOffset);
      wrotePrefix = true;
    }
    if (wrotePrefix) {
      buffer.write(
        fileName != null && lineNumber == null && byteOffset == null
            ? (fileNameSeparator ?? separator)
            : separator,
      );
    }
    buffer.write(line);
    buffer.write(terminator);
    return buffer.toString();
  }

  Future<_GrepParseResult> _parseGrepOptions(List<String> arguments) async {
    bool fixedStrings = false;
    bool ignoreCase = false;
    bool lineNumber = false;
    bool invertMatch = false;
    bool countOnly = false;
    bool quiet = false;
    bool wordRegexp = false;
    bool lineRegexp = false;
    bool onlyMatching = false;
    bool withFileName = false;
    bool noFileName = false;
    bool filesWithMatches = false;
    bool filesWithoutMatch = false;
    bool noMessages = false;
    String? stdinLabel;
    bool byteOffset = false;
    bool nullFileName = false;
    bool nullData = false;
    bool lineBuffered = false;
    bool perlRegexp = false;
    _GrepDirectoryMode directoryMode = _GrepDirectoryMode.read;
    bool dereferenceRecursive = false;
    int beforeContext = 0;
    int afterContext = 0;
    int? maxCount;
    _GrepBinaryMode binaryMode = _GrepBinaryMode.binary;
    _GrepColorMode colorMode = _GrepColorMode.never;
    _GrepCompressionMode compressionMode = _GrepCompressionMode.none;
    final List<String> patterns = <String>[];
    final List<String> files = <String>[];
    final List<String> includeGlobs = <String>[];
    final List<String> excludeGlobs = <String>[];
    final List<String> excludeDirGlobs = <String>[];
    int index = 0;

    String? consumeOptionValue(String argument, int optionIndex) {
      if (optionIndex + 1 < argument.length) {
        return argument.substring(optionIndex + 1);
      }
      if (index + 1 >= arguments.length) {
        return null;
      }
      index += 1;
      return arguments[index];
    }

    int? parseCount(String rawValue, String optionLabel) {
      final int? parsed = int.tryParse(rawValue);
      if (parsed == null || parsed < 0) {
        return null;
      }
      return parsed;
    }

    Future<_GrepParseFailure?> appendFileLines(
      String value,
      List<String> target,
    ) async {
      final File file = File(environment.resolvePath(value));
      if (!await file.exists()) {
        return _GrepParseFailure(
          DashExecutionResult(
            exitCode: 2,
            stdoutBytes: const <int>[],
            stderrBytes: utf8.encode(
              'grep: $value: No such file or directory\n',
            ),
          ),
        );
      }
      try {
        target.addAll(await file.readAsLines(encoding: const Utf8Codec()));
      } on FileSystemException catch (error) {
        return _GrepParseFailure(
          DashExecutionResult(
            exitCode: 2,
            stdoutBytes: const <int>[],
            stderrBytes: utf8.encode(
              'grep: $value: ${_fileErrorMessage(error)}\n',
            ),
          ),
        );
      }
      return null;
    }

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (argument.startsWith('--')) {
        final int equalsIndex = argument.indexOf('=');
        final String option = equalsIndex == -1
            ? argument.substring(2)
            : argument.substring(2, equalsIndex);
        final String? attachedValue = equalsIndex == -1
            ? null
            : argument.substring(equalsIndex + 1);

        String? consumeLongValue() {
          if (attachedValue != null) {
            return attachedValue;
          }
          if (index + 1 >= arguments.length) {
            return null;
          }
          index += 1;
          return arguments[index];
        }

        switch (option) {
          case 'extended-regexp':
            break;
          case 'fixed-strings':
            fixedStrings = true;
          case 'perl-regexp':
            perlRegexp = true;
          case 'ignore-case':
            ignoreCase = true;
          case 'line-number':
            lineNumber = true;
          case 'invert-match':
            invertMatch = true;
          case 'count':
            countOnly = true;
          case 'quiet':
          case 'silent':
            quiet = true;
          case 'word-regexp':
            wordRegexp = true;
          case 'line-regexp':
            lineRegexp = true;
          case 'only-matching':
            onlyMatching = true;
          case 'null':
            nullFileName = true;
          case 'null-data':
            nullData = true;
          case 'line-buffered':
            lineBuffered = true;
          case 'with-filename':
            withFileName = true;
            noFileName = false;
          case 'no-filename':
            noFileName = true;
            withFileName = false;
          case 'files-with-matches':
            filesWithMatches = true;
            filesWithoutMatch = false;
          case 'files-without-match':
            filesWithoutMatch = true;
            filesWithMatches = false;
          case 'no-messages':
            noMessages = true;
          case 'recursive':
            directoryMode = _GrepDirectoryMode.recurse;
          case 'dereference-recursive':
            directoryMode = _GrepDirectoryMode.recurse;
            dereferenceRecursive = true;
          case 'label':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- label');
            }
            stdinLabel = value;
          case 'color':
          case 'colour':
            final String value = attachedValue ?? 'always';
            switch (value) {
              case 'always':
              case 'yes':
              case 'force':
                colorMode = _GrepColorMode.always;
              case 'never':
              case 'no':
              case 'none':
                colorMode = _GrepColorMode.never;
              case 'auto':
              case 'tty':
              case 'if-tty':
                colorMode = _GrepColorMode.auto;
              default:
                return _grepUsageError('invalid argument for --$option: $value');
            }
          case 'directories':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- directories');
            }
            switch (value) {
              case 'read':
                directoryMode = _GrepDirectoryMode.read;
              case 'skip':
                directoryMode = _GrepDirectoryMode.skip;
              case 'recurse':
                directoryMode = _GrepDirectoryMode.recurse;
              default:
                return _grepUsageError('invalid argument for --directories: $value');
            }
          case 'text':
            binaryMode = _GrepBinaryMode.text;
          case 'binary-files':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- binary-files');
            }
            switch (value) {
              case 'binary':
                binaryMode = _GrepBinaryMode.binary;
              case 'text':
                binaryMode = _GrepBinaryMode.text;
              case 'without-match':
                binaryMode = _GrepBinaryMode.withoutMatch;
              default:
                return _grepUsageError('invalid argument for --binary-files: $value');
            }
          case 'binary':
            binaryMode = _GrepBinaryMode.binary;
          case 'bz2decompress':
            compressionMode = _GrepCompressionMode.bzip2;
          case 'lzma':
            compressionMode = _GrepCompressionMode.lzma;
          case 'include':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- include');
            }
            includeGlobs.add(value);
          case 'exclude':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- exclude');
            }
            excludeGlobs.add(value);
          case 'exclude-from':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError(
                'option requires an argument -- exclude-from',
              );
            }
            final _GrepParseFailure? failure = await appendFileLines(
              value,
              excludeGlobs,
            );
            if (failure != null) {
              return failure;
            }
          case 'exclude-dir':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- exclude-dir');
            }
            excludeDirGlobs.add(value);
          case 'max-count':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- max-count');
            }
            final int? parsed = parseCount(value, '--max-count');
            if (parsed == null) {
              return _grepUsageError('invalid max count: $value');
            }
            maxCount = parsed;
          case 'after-context':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- after-context');
            }
            final int? parsed = parseCount(value, '--after-context');
            if (parsed == null) {
              return _grepUsageError('invalid context length: $value');
            }
            afterContext = parsed;
          case 'before-context':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- before-context');
            }
            final int? parsed = parseCount(value, '--before-context');
            if (parsed == null) {
              return _grepUsageError('invalid context length: $value');
            }
            beforeContext = parsed;
          case 'context':
            final String? value = consumeLongValue();
            if (value == null) {
              return _grepUsageError('option requires an argument -- context');
            }
            final int? parsed = parseCount(value, '--context');
            if (parsed == null) {
              return _grepUsageError('invalid context length: $value');
            }
            beforeContext = parsed;
            afterContext = parsed;
          default:
            return _grepUsageError('unsupported option: --$option');
        }
        index += 1;
        continue;
      }
      if (RegExp(r'^-\d+$').hasMatch(argument)) {
        final int? parsed = int.tryParse(argument.substring(1));
        if (parsed == null) {
          return _grepUsageError('invalid context length: ${argument.substring(1)}');
        }
        beforeContext = parsed;
        afterContext = parsed;
        index += 1;
        continue;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (
        int optionIndex = 1;
        optionIndex < argument.length;
        optionIndex += 1
      ) {
        final String option = argument[optionIndex];
        switch (option) {
          case 'E':
            break;
          case 'F':
            fixedStrings = true;
          case 'P':
            perlRegexp = true;
          case 'i':
            ignoreCase = true;
          case 'n':
            lineNumber = true;
          case 'v':
            invertMatch = true;
          case 'c':
            countOnly = true;
          case 'q':
            quiet = true;
          case 'w':
            wordRegexp = true;
          case 'x':
            lineRegexp = true;
          case 'o':
            onlyMatching = true;
          case 'H':
            withFileName = true;
            noFileName = false;
          case 'h':
            noFileName = true;
            withFileName = false;
          case 'l':
            filesWithMatches = true;
            filesWithoutMatch = false;
          case 'L':
            filesWithoutMatch = true;
            filesWithMatches = false;
          case 's':
            noMessages = true;
          case 'b':
            byteOffset = true;
          case 'Z':
            nullFileName = true;
          case 'z':
            nullData = true;
          case 'd':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _grepUsageError('option requires an argument -- d');
            }
            switch (value) {
              case 'read':
                directoryMode = _GrepDirectoryMode.read;
              case 'skip':
                directoryMode = _GrepDirectoryMode.skip;
              case 'recurse':
                directoryMode = _GrepDirectoryMode.recurse;
              default:
                return _grepUsageError('invalid argument for -d: $value');
            }
            optionIndex = argument.length;
          case 'r':
            directoryMode = _GrepDirectoryMode.recurse;
          case 'R':
            directoryMode = _GrepDirectoryMode.recurse;
            dereferenceRecursive = true;
          case 'a':
            binaryMode = _GrepBinaryMode.text;
          case 'I':
            binaryMode = _GrepBinaryMode.withoutMatch;
          case 'U':
            binaryMode = _GrepBinaryMode.binary;
          case 'J':
            compressionMode = _GrepCompressionMode.bzip2;
          case 'M':
            compressionMode = _GrepCompressionMode.lzma;
          case 'e':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _grepUsageError('option requires an argument -- e');
            }
            patterns.add(value);
            optionIndex = argument.length;
          case 'f':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _grepUsageError('option requires an argument -- f');
            }
            final _GrepParseFailure? failure = await appendFileLines(
              value,
              patterns,
            );
            if (failure != null) {
              return failure;
            }
            optionIndex = argument.length;
          case 'm':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _grepUsageError('option requires an argument -- m');
            }
            final int? parsed = parseCount(value, '-m');
            if (parsed == null) {
              return _grepUsageError('invalid max count: $value');
            }
            maxCount = parsed;
            optionIndex = argument.length;
          case 'A':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _grepUsageError('option requires an argument -- A');
            }
            final int? parsed = parseCount(value, '-A');
            if (parsed == null) {
              return _grepUsageError('invalid context length: $value');
            }
            afterContext = parsed;
            optionIndex = argument.length;
          case 'B':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _grepUsageError('option requires an argument -- B');
            }
            final int? parsed = parseCount(value, '-B');
            if (parsed == null) {
              return _grepUsageError('invalid context length: $value');
            }
            beforeContext = parsed;
            optionIndex = argument.length;
          case 'C':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _grepUsageError('option requires an argument -- C');
            }
            final int? parsed = parseCount(value, '-C');
            if (parsed == null) {
              return _grepUsageError('invalid context length: $value');
            }
            beforeContext = parsed;
            afterContext = parsed;
            optionIndex = argument.length;
          default:
            return _grepUsageError('unsupported option: -$option');
        }
      }
      index += 1;
    }

    if (patterns.isEmpty) {
      if (index >= arguments.length) {
        return _grepUsageError('pattern required');
      }
      patterns.add(arguments[index]);
      index += 1;
    }

    files.addAll(arguments.sublist(index));

    return _GrepParseSuccess(
      _GrepOptions(
        patterns: patterns,
        files: files,
        fixedStrings: fixedStrings,
        ignoreCase: ignoreCase,
        lineNumber: lineNumber,
        invertMatch: invertMatch,
        countOnly: countOnly,
        quiet: quiet,
        wordRegexp: wordRegexp,
        lineRegexp: lineRegexp,
        onlyMatching: onlyMatching,
        withFileName: withFileName,
        noFileName: noFileName,
        filesWithMatches: filesWithMatches,
        filesWithoutMatch: filesWithoutMatch,
        noMessages: noMessages,
        stdinLabel: stdinLabel,
        byteOffset: byteOffset,
        nullFileName: nullFileName,
        nullData: nullData,
        lineBuffered: lineBuffered,
        perlRegexp: perlRegexp,
        beforeContext: beforeContext,
        afterContext: afterContext,
        maxCount: maxCount,
        recursive: directoryMode == _GrepDirectoryMode.recurse,
        directoryMode: directoryMode,
        dereferenceRecursive: dereferenceRecursive,
        includeGlobs: includeGlobs,
        excludeGlobs: excludeGlobs,
        excludeDirGlobs: excludeDirGlobs,
        binaryMode: binaryMode,
        colorMode: colorMode,
        compressionMode: compressionMode,
      ),
    );
  }

  _GrepParseFailure _grepUsageError(String message) {
    return _GrepParseFailure(
      DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('grep: $message\n'),
      ),
    );
  }

  _GrepMatcher _buildGrepMatcher(_GrepOptions options) {
    if (options.patterns.isEmpty) {
      return const _GrepMatcher(null);
    }

    String wrapPattern(String pattern) {
      final String source = options.fixedStrings
          ? RegExp.escape(pattern)
          : pattern;
      if (options.lineRegexp) {
        return '^(?:$source)\$';
      }
      if (options.wordRegexp) {
        return r'(?<![A-Za-z0-9_])(?:' + source + r')(?![A-Za-z0-9_])';
      }
      return source;
    }

    final String combinedPattern = options.patterns
        .map(wrapPattern)
        .map((String pattern) => '(?:$pattern)')
        .join('|');
    return _GrepMatcher(
      RegExp(combinedPattern, caseSensitive: !options.ignoreCase),
    );
  }

  Future<List<_GrepInputSource>> _resolveGrepInputs(_GrepOptions options) async {
    if (options.files.isEmpty) {
      return <_GrepInputSource>[
        _GrepInputSource.stdin(label: options.stdinLabel),
      ];
    }

    final List<_GrepInputSource> resolvedInputs = <_GrepInputSource>[];
    for (final String operand in options.files) {
      if (operand == '-') {
        resolvedInputs.add(_GrepInputSource.stdin(label: options.stdinLabel));
        continue;
      }

      final String resolvedPath = environment.resolvePath(operand);
      final String displayOperand = _normalizeGrepOperandDisplayPath(operand);
      final bool operandRequestsDirectory = _grepOperandRequestsDirectory(
        operand,
      );
      late final FileSystemEntityType type;
      try {
        type = await FileSystemEntity.type(resolvedPath, followLinks: false);
      } on FileSystemException catch (error) {
        resolvedInputs.add(
          _GrepInputSource.error(
            displayName: operand,
            errorMessage: 'grep: $operand: ${_fileErrorMessage(error)}\n',
          ),
        );
        continue;
      }

      final FileSystemEntityType followedType =
          type == FileSystemEntityType.link
          ? await FileSystemEntity.type(resolvedPath, followLinks: true)
          : type;

      final bool treatAsDirectory =
          type == FileSystemEntityType.directory ||
          (type == FileSystemEntityType.link &&
              followedType == FileSystemEntityType.directory &&
              (options.directoryMode == _GrepDirectoryMode.read ||
                  operandRequestsDirectory));

      if (treatAsDirectory) {
        if (options.directoryMode == _GrepDirectoryMode.skip) {
          continue;
        }
        if (options.directoryMode != _GrepDirectoryMode.recurse) {
          resolvedInputs.add(
            _GrepInputSource.error(
              displayName: displayOperand,
              errorMessage: 'grep: $displayOperand: Is a directory\n',
            ),
          );
          continue;
        }
        if (_grepMatchesAnyGlob(
          _basename(resolvedPath),
          displayPath: displayOperand,
          globs: options.excludeDirGlobs,
        )) {
          continue;
        }
        resolvedInputs.addAll(
          _walkGrepDirectory(
            rootResolvedPath: resolvedPath,
            rootOperand: displayOperand,
            options: options,
          ),
        );
        continue;
      }

      if (type == FileSystemEntityType.link && options.recursive) {
        continue;
      }

      resolvedInputs.add(
        _GrepInputSource.file(path: displayOperand, resolvedPath: resolvedPath),
      );
    }

    return resolvedInputs;
  }

  List<_GrepInputSource> _walkGrepDirectory({
    required String rootResolvedPath,
    required String rootOperand,
    required _GrepOptions options,
  }) {
    final bool absoluteDisplay =
        rootOperand.startsWith(Platform.pathSeparator) ||
        RegExp(r'^[A-Za-z]:[\\/]').hasMatch(rootOperand);
    final List<_GrepInputSource> collected = <_GrepInputSource>[];
    final List<String> pendingDirectories = <String>[rootResolvedPath];

    while (pendingDirectories.isNotEmpty) {
      final String directoryPath = pendingDirectories.removeLast();
      final Directory directory = Directory(directoryPath);
      late final List<FileSystemEntity> children;
      try {
        children = directory.listSync(followLinks: false);
        children.sort(
          (FileSystemEntity left, FileSystemEntity right) => left.path.compareTo(
            right.path,
          ),
        );
      } on FileSystemException catch (error) {
        collected.add(
          _GrepInputSource.error(
            displayName: absoluteDisplay
                ? directoryPath
                : _relativePathFromWorkingDirectory(directoryPath),
            errorMessage:
                'grep: ${absoluteDisplay ? directoryPath : _relativePathFromWorkingDirectory(directoryPath)}: ${_fileErrorMessage(error)}\n',
          ),
        );
        continue;
      }

      for (final FileSystemEntity child in children.reversed) {
        if (child is Link) {
          continue;
        }
        final String childPath = child.path;
        final String name = _basename(childPath);
        late final FileSystemEntityType followedType;
        try {
          followedType = FileSystemEntity.typeSync(childPath, followLinks: false);
        } on FileSystemException catch (error) {
          final String displayName = absoluteDisplay
              ? childPath
              : _relativePathFromWorkingDirectory(childPath);
          collected.add(
            _GrepInputSource.error(
              displayName: displayName,
              errorMessage: 'grep: $displayName: ${_fileErrorMessage(error)}\n',
            ),
          );
          continue;
        }

        if (followedType == FileSystemEntityType.directory) {
          if (_grepMatchesAnyGlob(
            name,
            displayPath: absoluteDisplay
                ? childPath
                : _relativePathFromWorkingDirectory(childPath),
            globs: options.excludeDirGlobs,
          )) {
            continue;
          }
          pendingDirectories.add(childPath);
          continue;
        }

        if (followedType != FileSystemEntityType.file) {
          continue;
        }

        final String displayName = absoluteDisplay
            ? childPath
            : _relativePathFromWorkingDirectory(childPath);
        if (!_grepShouldIncludePath(
          displayName,
          name: name,
          options: options,
        )) {
          continue;
        }

        collected.add(
          _GrepInputSource.file(path: displayName, resolvedPath: childPath),
        );
      }
    }

    collected.sort(
      (_GrepInputSource left, _GrepInputSource right) =>
          left.displayName.compareTo(right.displayName),
    );
    return collected;
  }

  bool _grepShouldIncludePath(
    String displayPath, {
    required String name,
    required _GrepOptions options,
  }) {
    if (options.includeGlobs.isNotEmpty &&
        !_grepMatchesAnyGlob(
          name,
          displayPath: displayPath,
          globs: options.includeGlobs,
        )) {
      return false;
    }
    if (_grepMatchesAnyGlob(
      name,
      displayPath: displayPath,
      globs: options.excludeGlobs,
    )) {
      return false;
    }
    return true;
  }

  bool _grepOperandRequestsDirectory(String operand) {
    if (operand == Platform.pathSeparator) {
      return true;
    }
    if (Platform.isWindows) {
      return operand.endsWith(r'\') || operand.endsWith('/');
    }
    return operand.endsWith(Platform.pathSeparator);
  }

  String _normalizeGrepOperandDisplayPath(String operand) {
    if (operand == Platform.pathSeparator) {
      return operand;
    }
    int end = operand.length;
    while (
      end > 1 &&
      (operand[end - 1] == Platform.pathSeparator ||
          (Platform.isWindows &&
              (operand[end - 1] == r'\' || operand[end - 1] == '/')))
    ) {
      end -= 1;
    }
    return operand.substring(0, end);
  }

  bool _grepMatchesAnyGlob(
    String name, {
    required String displayPath,
    required List<String> globs,
  }) {
    for (final String pattern in globs) {
      final String subject = pattern.contains(Platform.pathSeparator)
          ? displayPath
          : name;
      if (_compileShellPattern(
        pattern,
        pathMode: pattern.contains(Platform.pathSeparator),
      ).hasMatch(subject)) {
        return true;
      }
    }
    return false;
  }

  Future<_GrepLoadedSourceResult> _loadGrepSource(
    _GrepInputSource input, {
    required _GrepOptions options,
    required _RuntimeFileDescriptor stdinDescriptor,
  }) async {
    late List<int> bytes;
    if (input.fromStdin) {
      if (options.compressionMode == _GrepCompressionMode.bzip2) {
        return _GrepLoadedSourceFailure(
          utf8.encode('grep: ${input.displayName}: Illegal seek\n'),
          exitCode: 1,
        );
      }
      if (options.compressionMode == _GrepCompressionMode.lzma) {
        return _GrepLoadedSourceFailure(
          utf8.encode('grep: ${input.displayName}: Undefined error: 0\n'),
          exitCode: 1,
        );
      }
      final _DescriptorReadResult readResult = await _readDescriptorBytes(
        0,
        stdinDescriptor,
      );
      if (readResult case _DescriptorReadFailure(:final stderrBytes)) {
        return _GrepLoadedSourceFailure(stderrBytes);
      }
      bytes = (readResult as _DescriptorReadSuccess).bytes;
    } else {
      try {
        bytes = await File(input.resolvedPath!).readAsBytes();
      } on PathNotFoundException {
        return _GrepLoadedSourceFailure(
          options.noMessages
              ? const <int>[]
              : utf8.encode(
                  'grep: ${input.displayName}: No such file or directory\n',
                ),
        );
      } on FileSystemException catch (error) {
        return _GrepLoadedSourceFailure(
          options.noMessages
              ? const <int>[]
              : utf8.encode(
                  'grep: ${input.displayName}: ${_fileErrorMessage(error)}\n',
                ),
        );
      }

      if (options.compressionMode == _GrepCompressionMode.bzip2 &&
          bytes.length >= 3 &&
          bytes[0] == 0x42 &&
          bytes[1] == 0x5a &&
          bytes[2] == 0x68) {
        try {
          final ProcessResult result = await Process.run(
            'bzip2',
            <String>['-dc', input.resolvedPath!],
            stdoutEncoding: null,
            stderrEncoding: null,
          );
          if (result.exitCode != 0) {
            return _GrepLoadedSourceFailure(
              options.noMessages
                  ? const <int>[]
                  : utf8.encode(
                      'grep: ${input.displayName}: failed to decompress bzip2 input\n',
                    ),
            );
          }
          bytes = List<int>.from(result.stdout as List<int>);
        } on ProcessException {
          return _GrepLoadedSourceFailure(
            options.noMessages
                ? const <int>[]
                : utf8.encode(
                    'grep: ${input.displayName}: failed to decompress bzip2 input\n',
                  ),
          );
        }
      }

      if (options.compressionMode == _GrepCompressionMode.lzma) {
        try {
          final ProcessResult result = await Process.run(
            'lzma',
            <String>['-dc', input.resolvedPath!],
            stdoutEncoding: null,
            stderrEncoding: null,
          );
          if (result.exitCode != 0) {
            return _GrepLoadedSourceFailure(
              options.noMessages
                  ? const <int>[]
                  : utf8.encode('grep: ${input.displayName}: Undefined error: 0\n'),
            );
          }
          bytes = List<int>.from(result.stdout as List<int>);
        } on ProcessException {
          return _GrepLoadedSourceFailure(
            options.noMessages
                ? const <int>[]
                : utf8.encode('grep: ${input.displayName}: Undefined error: 0\n'),
          );
        }
      }
    }

    final bool isBinary = !options.nullData && bytes.contains(0);
    return _GrepLoadedSourceSuccess(
      _GrepLoadedSource(
        records: _splitGrepRecords(bytes, nullData: options.nullData),
        isBinary: isBinary,
      ),
    );
  }

  List<_GrepRecord> _splitGrepRecords(List<int> bytes, {required bool nullData}) {
    if (bytes.isEmpty) {
      return const <_GrepRecord>[];
    }

    final int delimiter = nullData ? 0 : 10;
    final List<_GrepRecord> records = <_GrepRecord>[];
    int start = 0;
    for (int index = 0; index < bytes.length; index += 1) {
      if (bytes[index] != delimiter) {
        continue;
      }
      records.add(
        _GrepRecord(
          text: utf8.decode(bytes.sublist(start, index), allowMalformed: true),
          byteOffset: start,
        ),
      );
      start = index + 1;
    }
    if (start < bytes.length) {
      records.add(
        _GrepRecord(
          text: utf8.decode(bytes.sublist(start), allowMalformed: true),
          byteOffset: start,
        ),
      );
    }
    return records;
  }

  _GrepSourceSuccess _processGrepLoadedSource(
    _GrepInputSource input, {
    required _GrepLoadedSource loaded,
    required _GrepMatcher matcher,
    required _GrepOptions options,
    required bool showFileName,
  }) {
    final BytesBuilder stdoutBuilder = BytesBuilder(copy: false);
    final List<int> selectedIndexes = <int>[];
    final String lineTerminator = options.nullData ? '\u0000' : '\n';

    for (int index = 0; index < loaded.records.length; index += 1) {
      final String line = loaded.records[index].text;
      final bool matched = matcher.matches(line);
      final bool selected = options.invertMatch ? !matched : matched;
      if (!selected) {
        continue;
      }
      selectedIndexes.add(index);
      if (options.quiet) {
        break;
      }
      if (options.maxCount != null &&
          selectedIndexes.length >= options.maxCount!) {
        break;
      }
    }

    final bool matched = selectedIndexes.isNotEmpty;

    if (loaded.isBinary && options.binaryMode == _GrepBinaryMode.withoutMatch) {
      return _GrepSourceSuccess(
        stdoutBytes: stdoutBuilder.takeBytes(),
        matched: false,
      );
    }

    if (options.quiet) {
      return _GrepSourceSuccess(
        stdoutBytes: const <int>[],
        matched: matched,
      );
    }

    if (options.filesWithMatches) {
      if (matched) {
        stdoutBuilder.add(
          utf8.encode(
            '${input.displayName}${options.nullFileName ? '\u0000' : '\n'}',
          ),
        );
      }
      return _GrepSourceSuccess(
        stdoutBytes: stdoutBuilder.takeBytes(),
        matched: matched,
      );
    }

    if (options.filesWithoutMatch) {
      if (!matched) {
        stdoutBuilder.add(
          utf8.encode(
            '${input.displayName}${options.nullFileName ? '\u0000' : '\n'}',
          ),
        );
      }
      return _GrepSourceSuccess(
        stdoutBytes: stdoutBuilder.takeBytes(),
        matched: matched,
      );
    }

    if (options.countOnly) {
      stdoutBuilder.add(
        utf8.encode(
          _formatGrepOutputLine(
            '${selectedIndexes.length}',
            fileName: showFileName ? input.displayName : null,
            fileNameSeparator: options.nullFileName ? '\u0000' : null,
          ),
        ),
      );
      return _GrepSourceSuccess(
        stdoutBytes: stdoutBuilder.takeBytes(),
        matched: matched,
      );
    }

    if (loaded.isBinary &&
        options.binaryMode == _GrepBinaryMode.binary &&
        matched) {
      stdoutBuilder.add(
        utf8.encode('Binary file ${input.displayName} matches\n'),
      );
      return _GrepSourceSuccess(
        stdoutBytes: stdoutBuilder.takeBytes(),
        matched: true,
      );
    }

    if (options.onlyMatching &&
        !options.invertMatch &&
        options.beforeContext == 0 &&
        options.afterContext == 0) {
      for (final int selectedIndex in selectedIndexes) {
        for (final RegExpMatch match in matcher.onlyMatchingMatches(
          loaded.records[selectedIndex].text,
        )) {
          final String piece = match.group(0) ?? '';
          final String formattedPiece = options.colorMode == _GrepColorMode.always
              ? _colorizeGrepMatch(piece)
              : piece;
          stdoutBuilder.add(
            utf8.encode(
              _formatGrepOutputLine(
                formattedPiece,
                fileName: showFileName ? input.displayName : null,
                lineNumber: options.lineNumber ? selectedIndex + 1 : null,
                byteOffset: options.byteOffset
                    ? loaded.records[selectedIndex].byteOffset +
                          match.start
                    : null,
                fileNameSeparator: options.nullFileName ? '\u0000' : null,
              ),
            ),
          );
        }
      }
      return _GrepSourceSuccess(
        stdoutBytes: stdoutBuilder.takeBytes(),
        matched: matched,
      );
    }

    if (options.beforeContext == 0 && options.afterContext == 0) {
      for (final int selectedIndex in selectedIndexes) {
        stdoutBuilder.add(
          utf8.encode(
            _formatGrepOutputLine(
              _formatGrepLineText(
                loaded.records[selectedIndex].text,
                matcher: matcher,
                options: options,
                selected: true,
              ),
              fileName: showFileName ? input.displayName : null,
              lineNumber: options.lineNumber ? selectedIndex + 1 : null,
              byteOffset: options.byteOffset
                  ? loaded.records[selectedIndex].byteOffset
                  : null,
              fileNameSeparator: options.nullFileName ? '\u0000' : null,
              terminator: lineTerminator,
            ),
          ),
        );
      }
      return _GrepSourceSuccess(
        stdoutBytes: stdoutBuilder.takeBytes(),
        matched: matched,
      );
    }

    final Set<int> selectedSet = selectedIndexes.toSet();
    final List<({int start, int end})> blocks = <({int start, int end})>[];
    for (final int selectedIndex in selectedIndexes) {
      final int start = math.max(0, selectedIndex - options.beforeContext);
      final int end = math.min(
        loaded.records.length - 1,
        selectedIndex + options.afterContext,
      );
      if (blocks.isEmpty || start > blocks.last.end + 1) {
        blocks.add((start: start, end: end));
      } else {
        blocks[blocks.length - 1] = (
          start: blocks.last.start,
          end: math.max(blocks.last.end, end),
        );
      }
    }

    for (int blockIndex = 0; blockIndex < blocks.length; blockIndex += 1) {
      if (blockIndex > 0) {
        stdoutBuilder.add(utf8.encode('--\n'));
      }
      final ({int start, int end}) block = blocks[blockIndex];
      for (int lineIndex = block.start; lineIndex <= block.end; lineIndex += 1) {
        final bool isSelectedLine = selectedSet.contains(lineIndex);
        stdoutBuilder.add(
          utf8.encode(
            _formatGrepOutputLine(
              _formatGrepLineText(
                loaded.records[lineIndex].text,
                matcher: matcher,
                options: options,
                selected: isSelectedLine,
              ),
              fileName: showFileName ? input.displayName : null,
              lineNumber: options.lineNumber ? lineIndex + 1 : null,
              byteOffset: options.byteOffset
                  ? loaded.records[lineIndex].byteOffset
                  : null,
              separator: isSelectedLine ? ':' : '-',
              fileNameSeparator: options.nullFileName ? '\u0000' : null,
              terminator: lineTerminator,
            ),
          ),
        );
      }
    }

    return _GrepSourceSuccess(
      stdoutBytes: stdoutBuilder.takeBytes(),
      matched: matched,
    );
  }

  String _formatGrepLineText(
    String line, {
    required _GrepMatcher matcher,
    required _GrepOptions options,
    required bool selected,
  }) {
    if (!selected ||
        options.colorMode != _GrepColorMode.always ||
        options.invertMatch) {
      return line;
    }
    return matcher.colorize(line);
  }

  String _colorizeGrepMatch(String text) {
    return '\u001b[01;31m\u001b[K$text\u001b[m\u001b[K';
  }

  Future<DashExecutionResult> _runInternalSed(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
  }) async {
    final _SedParseResult parsed = await _parseSedOptions(arguments);
    if (parsed case _SedParseFailure(:final result)) {
      return result;
    }

    final _SedOptions options = (parsed as _SedParseSuccess).options;
    if (options.inPlaceSuffix != null) {
      return _runInternalSedInPlace(options);
    }
    final List<_SedInputSource> inputs = options.files.isEmpty
        ? const <_SedInputSource>[_SedInputSource.stdin()]
        : options.files
              .map(
                (String path) => path == '-'
                    ? const _SedInputSource.stdin()
                    : _SedInputSource.file(path),
              )
              .toList(growable: false);
    final _SedInputCollection collection = await _collectSedInputLines(
      inputs,
      stdinDescriptor: stdinDescriptor,
    );
    final _SedExecutionResult execution;
    try {
      execution = _executeSedProgram(collection.lines, options);
    } on _SedExecutionException catch (error) {
      return DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('sed: ${error.message}\n'),
      );
    }

    return DashExecutionResult(
      exitCode: collection.sawError ? 2 : 0,
      stdoutBytes: execution.stdoutBytes,
      stderrBytes: collection.stderrBytes,
    );
  }

  Future<DashExecutionResult> _runInternalSedInPlace(
    _SedOptions options,
  ) async {
    if (options.files.isEmpty || options.files.contains('-')) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('sed: -I or -i may not be used with stdin\n'),
      );
    }

    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    bool sawError = false;

    for (final String path in options.files) {
      final String resolvedPath = environment.resolvePath(path);
      final File file = File(resolvedPath);
      late final List<int> originalBytes;
      try {
        originalBytes = await file.readAsBytes();
      } on FileSystemException catch (error) {
        sawError = true;
        stderrBuilder.add(
          utf8.encode('sed: $path: ${_fileErrorMessage(error)}\n'),
        );
        continue;
      }

      final _SedExecutionResult execution;
      try {
        execution = _executeSedProgram(
          _splitSedInputLines(originalBytes),
          options,
        );
      } on _SedExecutionException catch (error) {
        sawError = true;
        stderrBuilder.add(utf8.encode('sed: ${error.message}\n'));
        continue;
      }

      try {
        final String suffix = options.inPlaceSuffix!;
        if (suffix.isNotEmpty) {
          await File(
            '$resolvedPath$suffix',
          ).writeAsBytes(originalBytes, mode: FileMode.write, flush: true);
        }
        await file.writeAsBytes(
          execution.stdoutBytes,
          mode: FileMode.write,
          flush: true,
        );
      } on FileSystemException catch (error) {
        sawError = true;
        stderrBuilder.add(
          utf8.encode('sed: $path: ${_fileErrorMessage(error)}\n'),
        );
      }
    }

    return DashExecutionResult(
      exitCode: sawError ? 1 : 0,
      stdoutBytes: const <int>[],
      stderrBytes: stderrBuilder.takeBytes(),
    );
  }

  Future<_SedParseResult> _parseSedOptions(List<String> arguments) async {
    bool suppressAutoPrint = false;
    bool extendedRegex = false;
    String? inPlaceSuffix;
    final List<String> scriptSources = <String>[];
    final List<String> files = <String>[];
    int index = 0;

    String? consumeOptionValue(String argument, int optionIndex) {
      if (optionIndex + 1 < argument.length) {
        return argument.substring(optionIndex + 1);
      }
      if (index + 1 >= arguments.length) {
        return null;
      }
      index += 1;
      return arguments[index];
    }

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (
        int optionIndex = 1;
        optionIndex < argument.length;
        optionIndex += 1
      ) {
        final String option = argument[optionIndex];
        switch (option) {
          case 'n':
            suppressAutoPrint = true;
          case 'e':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _sedUsageError('option requires an argument -- e');
            }
            scriptSources.add(value);
            optionIndex = argument.length;
          case 'f':
            final String? value = consumeOptionValue(argument, optionIndex);
            if (value == null) {
              return _sedUsageError('option requires an argument -- f');
            }
            final File file = File(environment.resolvePath(value));
            if (!await file.exists()) {
              return _SedParseFailure(
                DashExecutionResult(
                  exitCode: 2,
                  stdoutBytes: const <int>[],
                  stderrBytes: utf8.encode(
                    'sed: can\'t read $value: No such file or directory\n',
                  ),
                ),
              );
            }
            try {
              scriptSources.add(await file.readAsString());
            } on FileSystemException catch (error) {
              return _SedParseFailure(
                DashExecutionResult(
                  exitCode: 2,
                  stdoutBytes: const <int>[],
                  stderrBytes: utf8.encode(
                    'sed: can\'t read $value: ${_fileErrorMessage(error)}\n',
                  ),
                ),
              );
            }
            optionIndex = argument.length;
          case 'E':
            extendedRegex = true;
          case 'r':
            extendedRegex = true;
          case 'i':
            if (optionIndex + 1 < argument.length) {
              inPlaceSuffix = argument.substring(optionIndex + 1);
              optionIndex = argument.length;
              continue;
            }
            if (index + 1 < arguments.length &&
                (arguments[index + 1].isEmpty ||
                    arguments[index + 1].startsWith('.'))) {
              index += 1;
              inPlaceSuffix = arguments[index];
            } else {
              inPlaceSuffix = '';
            }
            optionIndex = argument.length;
          default:
            return _sedUsageError('unsupported option: -$option');
        }
      }
      index += 1;
    }

    if (scriptSources.isEmpty) {
      if (index >= arguments.length) {
        return _sedUsageError('script required');
      }
      scriptSources.add(arguments[index]);
      index += 1;
    }

    files.addAll(arguments.sublist(index));
    final List<_SedCommand> commands = <_SedCommand>[];
    try {
      for (final String script in scriptSources) {
        commands.addAll(_parseSedScript(script, extendedRegex: extendedRegex));
      }
    } on _SedScriptException catch (error) {
      return _SedParseFailure(
        DashExecutionResult(
          exitCode: 2,
          stdoutBytes: const <int>[],
          stderrBytes: utf8.encode('sed: ${error.message}\n'),
        ),
      );
    }

    return _SedParseSuccess(
      _SedOptions(
        commands: commands,
        files: files,
        suppressAutoPrint: suppressAutoPrint,
        extendedRegex: extendedRegex,
        inPlaceSuffix: inPlaceSuffix,
        labelIndexes: _buildSedLabelIndexes(commands),
        selectorCount: _countSedSelectors(commands),
      ),
    );
  }

  _SedParseFailure _sedUsageError(String message) {
    return _SedParseFailure(
      DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('sed: $message\n'),
      ),
    );
  }

  Map<String, int> _buildSedLabelIndexes(List<_SedCommand> commands) {
    final Map<String, int> indexes = <String, int>{};
    for (int index = 0; index < commands.length; index += 1) {
      final _SedCommand command = commands[index];
      if (command.type != _SedCommandType.label || command.label == null) {
        continue;
      }
      indexes.putIfAbsent(command.label!, () => index);
    }
    return indexes;
  }

  int _countSedSelectors(List<_SedCommand> commands) {
    int maxId = -1;
    for (final _SedCommand command in commands) {
      for (final _SedSelector selector in command.inheritedSelectors) {
        if (selector.id > maxId) {
          maxId = selector.id;
        }
      }
    }
    return maxId + 1;
  }

  List<_SedCommand> _parseSedScript(
    String source, {
    required bool extendedRegex,
  }) {
    final _SedScriptCursor cursor = _SedScriptCursor(source);
    int nextSelectorId = 0;

    List<_SedCommand> parseCommands(
      List<_SedSelector> inheritedSelectors, {
      required bool insideBlock,
    }) {
      final List<_SedCommand> commands = <_SedCommand>[];

      while (true) {
        cursor.skipCommandSeparators();
        if (insideBlock && cursor.match('}')) {
          return commands;
        }
        if (cursor.isAtEnd) {
          if (insideBlock) {
            throw const _SedScriptException('missing }');
          }
          return commands;
        }

        final _SedAddress? startAddress = _tryParseSedAddress(
          cursor,
          extendedRegex: extendedRegex,
        );
        _SedAddress? endAddress;
        cursor.skipHorizontalWhitespace();
        if (startAddress != null && cursor.match(',')) {
          cursor.skipHorizontalWhitespace();
          endAddress = _tryParseSedAddress(
            cursor,
            extendedRegex: extendedRegex,
          );
          if (endAddress == null) {
            throw const _SedScriptException('missing second address');
          }
          cursor.skipHorizontalWhitespace();
        }

        bool invert = false;
        if (startAddress != null && cursor.match('!')) {
          invert = true;
          cursor.skipHorizontalWhitespace();
        }

        if (cursor.isAtEnd) {
          throw const _SedScriptException('missing command');
        }

        final _SedSelector? blockSelector = startAddress == null
            ? null
            : _SedSelector(
                id: nextSelectorId++,
                startAddress: startAddress,
                endAddress: endAddress,
                inverted: invert,
              );
        final List<_SedSelector> selectors = <_SedSelector>[
          ...inheritedSelectors,
          if (blockSelector != null) blockSelector,
        ];

        final String command = cursor.advance();
        switch (command) {
          case '{':
            commands.addAll(parseCommands(selectors, insideBlock: true));
          case ':':
            commands.add(
              _SedCommand.label(
                label: _readSedLabelArgument(cursor, required: false),
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'b':
            commands.add(
              _SedCommand.branch(
                label: _readSedLabelArgument(cursor, required: false),
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 't':
            commands.add(
              _SedCommand.testBranch(
                label: _readSedLabelArgument(cursor, required: false),
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'p':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.print(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'P':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.printFirst(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case '=':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.printLineNumber(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'l':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.listPattern(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'd':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.delete(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'D':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.deleteFirst(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'q':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.quit(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'n':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.next(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'N':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.appendNext(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'r':
            commands.add(
              _SedCommand.readFile(
                filePath: _readSedPathArgument(cursor),
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'w':
            commands.add(
              _SedCommand.writeFile(
                filePath: _readSedPathArgument(cursor),
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'y':
            commands.add(
              _parseSedTranslateCommand(
                cursor,
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'h':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.copyToHold(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'H':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.appendToHold(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'g':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.getHold(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'G':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.appendHold(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'x':
            _requireSedCommandBoundary(cursor, command);
            commands.add(
              _SedCommand.exchangeHold(
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'a':
            commands.add(
              _SedCommand.append(
                text: _readSedTextArgument(cursor),
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'i':
            commands.add(
              _SedCommand.insert(
                text: _readSedTextArgument(cursor),
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 'c':
            commands.add(
              _SedCommand.change(
                text: _readSedTextArgument(cursor),
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          case 's':
            commands.add(
              _parseSedSubstituteCommand(
                cursor,
                extendedRegex: extendedRegex,
                inheritedSelectors: inheritedSelectors,
                startAddress: startAddress,
                endAddress: endAddress,
                invert: invert,
              ),
            );
          default:
            throw _SedScriptException('unsupported command: $command');
        }
      }
    }

    return parseCommands(const <_SedSelector>[], insideBlock: false);
  }

  _SedCommand _parseSedSubstituteCommand(
    _SedScriptCursor cursor, {
    required bool extendedRegex,
    required List<_SedSelector> inheritedSelectors,
    required _SedAddress? startAddress,
    required _SedAddress? endAddress,
    required bool invert,
  }) {
    if (cursor.isAtEnd) {
      throw const _SedScriptException('missing substitute delimiter');
    }

    final String delimiter = cursor.advance();
    final String patternSource = cursor.readDelimited(delimiter);
    final String replacement = cursor.readDelimited(delimiter);
    bool global = false;
    bool ignoreCase = false;
    bool printOnSuccess = false;
    int? occurrence;
    String? writePath;
    while (!cursor.isAtEnd && !cursor.atCommandSeparator) {
      final String flag = cursor.peek;
      switch (flag) {
        case 'g':
          if (global || occurrence != null) {
            throw const _SedScriptException(
              "more than one number or 'g' in substitute flags",
            );
          }
          cursor.advance();
          global = true;
        case 'i':
        case 'I':
          cursor.advance();
          ignoreCase = true;
        case 'p':
          cursor.advance();
          printOnSuccess = true;
        case 'w':
          cursor.advance();
          if (writePath != null) {
            throw const _SedScriptException(
              "multiple 'w' flags in substitute command",
            );
          }
          writePath = _readSedPathArgument(cursor);
        case ' ':
        case '\t':
          cursor.advance();
          cursor.skipHorizontalWhitespace();
          if (!cursor.isAtEnd && !cursor.atCommandSeparator) {
            throw _SedScriptException(
              'unexpected substitute flag: ${cursor.peek}',
            );
          }
        default:
          if (_isDigit(flag)) {
            if (occurrence != null || global) {
              throw const _SedScriptException(
                "more than one number or 'g' in substitute flags",
              );
            }
            final StringBuffer digits = StringBuffer();
            while (!cursor.isAtEnd && _isDigit(cursor.peek)) {
              digits.write(cursor.advance());
            }
            occurrence = int.parse(digits.toString());
            if (occurrence <= 0) {
              throw const _SedScriptException(
                'number option to s command may not be zero',
              );
            }
            continue;
          }
          cursor.advance();
          throw _SedScriptException('unsupported substitute flag: $flag');
      }
    }

    return _SedCommand.substitute(
      pattern: _compileSedRegularExpression(
        patternSource,
        extendedRegex: extendedRegex,
        ignoreCase: ignoreCase,
      ),
      replacement: replacement,
      global: global,
      occurrence: occurrence,
      printOnSuccess: printOnSuccess,
      filePath: writePath,
      inheritedSelectors: inheritedSelectors,
      startAddress: startAddress,
      endAddress: endAddress,
      invert: invert,
    );
  }

  _SedCommand _parseSedTranslateCommand(
    _SedScriptCursor cursor, {
    required List<_SedSelector> inheritedSelectors,
    required _SedAddress? startAddress,
    required _SedAddress? endAddress,
    required bool invert,
  }) {
    if (cursor.isAtEnd) {
      throw const _SedScriptException('missing translate delimiter');
    }

    final String delimiter = cursor.advance();
    final String source = cursor.readDelimited(delimiter);
    final String destination = cursor.readDelimited(delimiter);
    if (source.runes.length != destination.runes.length) {
      throw const _SedScriptException(
        'strings for y command are different lengths',
      );
    }
    _requireSedCommandBoundary(cursor, 'y');
    return _SedCommand.transliterate(
      transliterateFrom: source,
      transliterateTo: destination,
      inheritedSelectors: inheritedSelectors,
      startAddress: startAddress,
      endAddress: endAddress,
      invert: invert,
    );
  }

  _SedAddress? _tryParseSedAddress(
    _SedScriptCursor cursor, {
    required bool extendedRegex,
  }) {
    if (cursor.isAtEnd) {
      return null;
    }

    if (cursor.peek == r'$') {
      cursor.advance();
      return const _SedAddress.lastLine();
    }

    if (_isDigit(cursor.peek)) {
      final StringBuffer digits = StringBuffer();
      while (!cursor.isAtEnd && _isDigit(cursor.peek)) {
        digits.write(cursor.advance());
      }
      return _SedAddress.lineNumber(int.parse(digits.toString()));
    }

    if (cursor.peek == '/') {
      cursor.advance();
      final String source = cursor.readDelimited('/');
      return _SedAddress.pattern(
        _compileSedRegularExpression(
          source,
          extendedRegex: extendedRegex,
          ignoreCase: false,
        ),
      );
    }

    return null;
  }

  RegExp _compileSedRegularExpression(
    String source, {
    required bool extendedRegex,
    required bool ignoreCase,
  }) {
    final String translatedSource = extendedRegex
        ? source
        : _translateSedBasicRegularExpression(source);
    try {
      return RegExp(translatedSource, caseSensitive: !ignoreCase);
    } on FormatException catch (error) {
      throw _SedScriptException('invalid regular expression: ${error.message}');
    }
  }

  String _translateSedBasicRegularExpression(String source) {
    final StringBuffer buffer = StringBuffer();
    bool escaped = false;
    bool inCharacterClass = false;
    bool characterClassCanClose = false;

    for (int index = 0; index < source.length; index += 1) {
      final String character = source[index];
      if (escaped) {
        if (!inCharacterClass && r'(){}+?|'.contains(character)) {
          buffer.write(character);
        } else {
          buffer.write(r'\');
          buffer.write(character);
        }
        escaped = false;
        continue;
      }

      if (character == r'\') {
        escaped = true;
        continue;
      }

      if (inCharacterClass) {
        buffer.write(character);
        if (characterClassCanClose && character == ']') {
          inCharacterClass = false;
        } else {
          characterClassCanClose = true;
        }
        continue;
      }

      if (character == '[') {
        inCharacterClass = true;
        characterClassCanClose = false;
        buffer.write(character);
        continue;
      }

      if (r'(){}+?|'.contains(character)) {
        buffer.write(r'\');
      }
      buffer.write(character);
    }

    if (escaped) {
      buffer.write(r'\');
    }

    return buffer.toString();
  }

  void _requireSedCommandBoundary(_SedScriptCursor cursor, String command) {
    cursor.skipHorizontalWhitespace();
    if (!cursor.isAtEnd && !cursor.atCommandSeparator) {
      throw _SedScriptException('unexpected text after $command command');
    }
  }

  String _readSedTextArgument(_SedScriptCursor cursor) {
    cursor.skipHorizontalWhitespace();
    if (cursor.match(r'\')) {
      if (cursor.match('\n')) {
        return cursor.readUntilCommandSeparator();
      }
      return cursor.readRestOfLine();
    }
    return cursor.readRestOfLine();
  }

  String? _readSedLabelArgument(
    _SedScriptCursor cursor, {
    required bool required,
  }) {
    cursor.skipHorizontalWhitespace();
    final String label = cursor.readRestOfLine().trim();
    if (required && label.isEmpty) {
      throw const _SedScriptException('missing label');
    }
    return label.isEmpty ? null : label;
  }

  String _readSedPathArgument(_SedScriptCursor cursor) {
    cursor.skipHorizontalWhitespace();
    final String path = cursor.readRestOfLine().trim();
    if (path.isEmpty) {
      throw const _SedScriptException('missing file name');
    }
    return path;
  }

  Future<_SedSourceReadResult> _readSedSourceLines(
    _SedInputSource input, {
    required _RuntimeFileDescriptor stdinDescriptor,
  }) async {
    if (input.fromStdin) {
      final _DescriptorReadResult readResult = await _readDescriptorBytes(
        0,
        stdinDescriptor,
      );
      if (readResult case _DescriptorReadFailure(:final stderrBytes)) {
        return _SedSourceReadFailure(stderrBytes);
      }
      return _SedSourceReadSuccess(
        _splitSedInputLines((readResult as _DescriptorReadSuccess).bytes),
      );
    }

    try {
      final List<int> bytes = await File(
        environment.resolvePath(input.path!),
      ).readAsBytes();
      return _SedSourceReadSuccess(_splitSedInputLines(bytes));
    } on FileSystemException catch (error) {
      return _SedSourceReadFailure(
        utf8.encode(
          'sed: can\'t read ${input.displayName}: ${_fileErrorMessage(error)}\n',
        ),
      );
    }
  }

  Future<_SedInputCollection> _collectSedInputLines(
    List<_SedInputSource> inputs, {
    required _RuntimeFileDescriptor stdinDescriptor,
  }) async {
    final List<String> lines = <String>[];
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    bool sawError = false;

    for (final _SedInputSource input in inputs) {
      final _SedSourceReadResult readResult = await _readSedSourceLines(
        input,
        stdinDescriptor: stdinDescriptor,
      );
      if (readResult case _SedSourceReadFailure(:final stderrBytes)) {
        sawError = true;
        stderrBuilder.add(stderrBytes);
        continue;
      }
      lines.addAll((readResult as _SedSourceReadSuccess).lines);
    }

    return _SedInputCollection(
      lines: lines,
      stderrBytes: stderrBuilder.takeBytes(),
      sawError: sawError,
    );
  }

  List<String> _splitSedInputLines(List<int> bytes) {
    if (bytes.isEmpty) {
      return const <String>[];
    }

    final String decoded = utf8.decode(bytes);
    final List<String> lines = decoded.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines;
  }

  _SedExecutionResult _executeSedProgram(
    List<String> lines,
    _SedOptions options,
  ) {
    final BytesBuilder stdoutBuilder = BytesBuilder(copy: false);
    final List<bool> localRangeActive = List<bool>.filled(
      options.commands.length,
      false,
    );
    final List<bool> inheritedRangeActive = List<bool>.filled(
      options.selectorCount,
      false,
    );
    final Map<String, int> labelIndexes = options.labelIndexes;
    final Set<String> initializedWriteFiles = <String>{};
    String holdSpace = '';
    bool quitRequested = false;
    int lineIndex = 0;
    String? pendingPatternSpace;
    int? pendingLineNumber;
    bool? pendingIsLastLine;
    bool pendingSubstitutionSucceeded = false;

    while (pendingPatternSpace != null || lineIndex < lines.length) {
      String patternSpace;
      int currentLineNumber;
      bool currentIsLastLine;
      bool substitutionSucceeded;
      if (pendingPatternSpace != null) {
        patternSpace = pendingPatternSpace;
        currentLineNumber = pendingLineNumber!;
        currentIsLastLine = pendingIsLastLine!;
        substitutionSucceeded = pendingSubstitutionSucceeded;
        pendingPatternSpace = null;
      } else {
        patternSpace = lines[lineIndex];
        currentLineNumber = lineIndex + 1;
        currentIsLastLine = lineIndex == lines.length - 1;
        substitutionSucceeded = false;
      }
      bool deleted = false;
      bool quitAfterCycle = false;
      bool branchToEnd = false;
      bool restartCycle = false;
      final List<List<int>> deferredOutputChunks = <List<int>>[];
      final Map<int, _SedAddressApplication> inheritedSelectorCache =
          <int, _SedAddressApplication>{};
      final Map<int, _SedAddressApplication> localSelectorCache =
          <int, _SedAddressApplication>{};
      int commandIndex = 0;

      while (commandIndex < options.commands.length) {
        final _SedCommand command = options.commands[commandIndex];
        final _SedAddressApplication application = _commandApplies(
          command,
          commandIndex: commandIndex,
          line: patternSpace,
          lineNumber: currentLineNumber,
          isLastLine: currentIsLastLine,
          localRangeActive: localRangeActive,
          inheritedRangeActive: inheritedRangeActive,
          inheritedSelectorCache: inheritedSelectorCache,
          localSelectorCache: localSelectorCache,
        );
        if (!application.applies) {
          commandIndex += 1;
          continue;
        }

        switch (command.type) {
          case _SedCommandType.label:
            break;
          case _SedCommandType.branch:
            final int? target = command.label == null
                ? null
                : labelIndexes[command.label!];
            if (command.label != null && target == null) {
              throw _SedExecutionException('undefined label: ${command.label}');
            }
            if (target == null) {
              branchToEnd = true;
            } else {
              commandIndex = target;
              continue;
            }
          case _SedCommandType.testBranch:
            final bool shouldBranch = substitutionSucceeded;
            substitutionSucceeded = false;
            if (shouldBranch) {
              final int? target = command.label == null
                  ? null
                  : labelIndexes[command.label!];
              if (command.label != null && target == null) {
                throw _SedExecutionException(
                  'undefined label: ${command.label}',
                );
              }
              if (target == null) {
                branchToEnd = true;
              } else {
                commandIndex = target;
                continue;
              }
            }
          case _SedCommandType.print:
            _writeSedText(stdoutBuilder, patternSpace);
          case _SedCommandType.printFirst:
            _writeSedText(stdoutBuilder, _firstPatternSpaceLine(patternSpace));
          case _SedCommandType.printLineNumber:
            _writeSedText(stdoutBuilder, '$currentLineNumber');
          case _SedCommandType.listPattern:
            _writeSedText(stdoutBuilder, _formatSedList(patternSpace));
          case _SedCommandType.delete:
            deleted = true;
            break;
          case _SedCommandType.deleteFirst:
            final int newlineIndex = patternSpace.indexOf('\n');
            if (newlineIndex == -1) {
              deleted = true;
              break;
            }
            patternSpace = patternSpace.substring(newlineIndex + 1);
            restartCycle = true;
            break;
          case _SedCommandType.quit:
            quitAfterCycle = true;
            break;
          case _SedCommandType.next:
            if (!options.suppressAutoPrint) {
              _writeSedText(stdoutBuilder, patternSpace);
            }
            for (final List<int> chunk in deferredOutputChunks) {
              stdoutBuilder.add(chunk);
            }
            deferredOutputChunks.clear();
            if (lineIndex + 1 >= lines.length) {
              deleted = true;
              lineIndex = lines.length;
              break;
            }
            lineIndex += 1;
            patternSpace = lines[lineIndex];
            currentLineNumber = lineIndex + 1;
            currentIsLastLine = lineIndex == lines.length - 1;
            substitutionSucceeded = false;
            inheritedSelectorCache.clear();
            localSelectorCache.clear();
          case _SedCommandType.appendNext:
            if (lineIndex + 1 >= lines.length) {
              deleted = true;
              lineIndex = lines.length;
              break;
            }
            lineIndex += 1;
            patternSpace = '$patternSpace\n${lines[lineIndex]}';
            currentLineNumber = lineIndex + 1;
            currentIsLastLine = lineIndex == lines.length - 1;
            substitutionSucceeded = false;
            inheritedSelectorCache.clear();
            localSelectorCache.clear();
          case _SedCommandType.readFile:
            final List<int> fileBytes = _readSedDeferredFile(command.filePath!);
            if (fileBytes.isNotEmpty) {
              deferredOutputChunks.add(fileBytes);
            }
          case _SedCommandType.writeFile:
            _writeSedPatternSpaceFile(
              path: command.filePath!,
              patternSpace: patternSpace,
              initializedWriteFiles: initializedWriteFiles,
            );
          case _SedCommandType.transliterate:
            patternSpace = _applySedTransliteration(patternSpace, command);
          case _SedCommandType.append:
            deferredOutputChunks.add(_sedLineChunk(command.text ?? ''));
          case _SedCommandType.insert:
            _writeSedText(stdoutBuilder, command.text ?? '');
          case _SedCommandType.change:
            final bool shouldWrite =
                command.endAddress == null || application.enteredRange;
            if (shouldWrite) {
              _writeSedText(stdoutBuilder, command.text ?? '');
            }
            deleted = true;
            break;
          case _SedCommandType.copyToHold:
            holdSpace = patternSpace;
          case _SedCommandType.appendToHold:
            holdSpace = holdSpace.isEmpty
                ? patternSpace
                : '$holdSpace\n$patternSpace';
          case _SedCommandType.getHold:
            patternSpace = holdSpace;
          case _SedCommandType.appendHold:
            patternSpace = holdSpace.isEmpty
                ? '$patternSpace\n'
                : '$patternSpace\n$holdSpace';
          case _SedCommandType.exchangeHold:
            final String previousPatternSpace = patternSpace;
            patternSpace = holdSpace;
            holdSpace = previousPatternSpace;
          case _SedCommandType.substitute:
            final _SedSubstitutionResult result = _applySedSubstitution(
              patternSpace,
              command,
            );
            patternSpace = result.patternSpace;
            substitutionSucceeded = substitutionSucceeded || result.substituted;
            if (result.substituted && command.printOnSuccess) {
              _writeSedText(stdoutBuilder, patternSpace);
            }
            if (result.substituted && command.filePath != null) {
              _writeSedPatternSpaceFile(
                path: command.filePath!,
                patternSpace: patternSpace,
                initializedWriteFiles: initializedWriteFiles,
              );
            }
        }

        if (deleted || restartCycle || quitAfterCycle || branchToEnd) {
          break;
        }
        commandIndex += 1;
      }

      if (restartCycle) {
        pendingPatternSpace = patternSpace;
        pendingLineNumber = currentLineNumber;
        pendingIsLastLine = currentIsLastLine;
        pendingSubstitutionSucceeded = substitutionSucceeded;
        continue;
      }
      if (!deleted && !options.suppressAutoPrint) {
        _writeSedText(stdoutBuilder, patternSpace);
      }
      for (final List<int> chunk in deferredOutputChunks) {
        stdoutBuilder.add(chunk);
      }
      if (quitAfterCycle) {
        quitRequested = true;
        break;
      }
      lineIndex += 1;
    }

    return _SedExecutionResult(
      stdoutBytes: stdoutBuilder.takeBytes(),
      quitRequested: quitRequested,
    );
  }

  _SedAddressApplication _commandApplies(
    _SedCommand command, {
    required int commandIndex,
    required String line,
    required int lineNumber,
    required bool isLastLine,
    required List<bool> localRangeActive,
    required List<bool> inheritedRangeActive,
    required Map<int, _SedAddressApplication> inheritedSelectorCache,
    required Map<int, _SedAddressApplication> localSelectorCache,
  }) {
    bool enteredRange = false;

    for (final _SedSelector selector in command.inheritedSelectors) {
      final _SedAddressApplication application = inheritedSelectorCache
          .putIfAbsent(
            selector.id,
            () => _applySedAddressSelector(
              startAddress: selector.startAddress,
              endAddress: selector.endAddress,
              inverted: selector.inverted,
              rangeIndex: selector.id,
              line: line,
              lineNumber: lineNumber,
              isLastLine: isLastLine,
              rangeActive: inheritedRangeActive,
            ),
          );
      if (!application.applies) {
        return const _SedAddressApplication(
          applies: false,
          enteredRange: false,
        );
      }
      enteredRange = enteredRange || application.enteredRange;
    }

    if (command.startAddress == null) {
      return _SedAddressApplication(applies: true, enteredRange: enteredRange);
    }

    final _SedAddressApplication application = localSelectorCache.putIfAbsent(
      commandIndex,
      () => _applySedAddressSelector(
        startAddress: command.startAddress!,
        endAddress: command.endAddress,
        inverted: command.invert,
        rangeIndex: commandIndex,
        line: line,
        lineNumber: lineNumber,
        isLastLine: isLastLine,
        rangeActive: localRangeActive,
      ),
    );
    if (!application.applies) {
      return const _SedAddressApplication(applies: false, enteredRange: false);
    }
    return _SedAddressApplication(
      applies: true,
      enteredRange: enteredRange || application.enteredRange,
    );
  }

  _SedAddressApplication _applySedAddressSelector({
    required _SedAddress startAddress,
    required _SedAddress? endAddress,
    required bool inverted,
    required int rangeIndex,
    required String line,
    required int lineNumber,
    required bool isLastLine,
    required List<bool> rangeActive,
  }) {
    final bool applies;
    bool enteredRange = false;

    if (endAddress == null) {
      applies = startAddress.matches(
        line,
        lineNumber: lineNumber,
        isLastLine: isLastLine,
      );
    } else {
      final bool activeBefore = rangeActive[rangeIndex];
      if (activeBefore) {
        if (endAddress.matches(
          line,
          lineNumber: lineNumber,
          isLastLine: isLastLine,
        )) {
          rangeActive[rangeIndex] = false;
        }
        return _SedAddressApplication(applies: !inverted, enteredRange: false);
      }

      if (!startAddress.matches(
        line,
        lineNumber: lineNumber,
        isLastLine: isLastLine,
      )) {
        return _SedAddressApplication(applies: inverted, enteredRange: false);
      }

      if (!endAddress.matches(
        line,
        lineNumber: lineNumber,
        isLastLine: isLastLine,
      )) {
        rangeActive[rangeIndex] = true;
      }
      enteredRange = true;
      return _SedAddressApplication(
        applies: !inverted,
        enteredRange: enteredRange,
      );
    }

    return _SedAddressApplication(
      applies: inverted ? !applies : applies,
      enteredRange: enteredRange,
    );
  }

  _SedSubstitutionResult _applySedSubstitution(
    String line,
    _SedCommand command,
  ) {
    final RegExp pattern = command.pattern!;

    String replacement(Match match) =>
        _expandSedReplacement(command.replacement ?? '', match as RegExpMatch);

    final Iterable<RegExpMatch> matches = pattern.allMatches(line);
    if (matches.isEmpty) {
      return _SedSubstitutionResult(patternSpace: line, substituted: false);
    }

    final StringBuffer buffer = StringBuffer();
    int previousEnd = 0;
    int matchIndex = 0;
    bool substituted = false;

    for (final RegExpMatch match in matches) {
      matchIndex += 1;
      final bool replaceThisMatch = command.global
          ? true
          : command.occurrence != null
          ? matchIndex == command.occurrence
          : !substituted;
      if (!replaceThisMatch) {
        continue;
      }

      buffer.write(line.substring(previousEnd, match.start));
      buffer.write(replacement(match));
      previousEnd = match.end;
      substituted = true;

      if (!command.global) {
        break;
      }
    }

    if (!substituted) {
      return _SedSubstitutionResult(patternSpace: line, substituted: false);
    }

    buffer.write(line.substring(previousEnd));
    return _SedSubstitutionResult(
      patternSpace: buffer.toString(),
      substituted: true,
    );
  }

  String _expandSedReplacement(String source, RegExpMatch match) {
    final StringBuffer result = StringBuffer();
    bool escaped = false;

    for (int index = 0; index < source.length; index += 1) {
      final String character = source[index];
      if (escaped) {
        if (_isDigit(character)) {
          final int groupIndex = int.parse(character);
          result.write(match.group(groupIndex) ?? '');
        } else {
          result.write(character);
        }
        escaped = false;
        continue;
      }

      if (character == r'\') {
        escaped = true;
        continue;
      }
      if (character == '&') {
        result.write(match.group(0) ?? '');
        continue;
      }
      result.write(character);
    }

    if (escaped) {
      result.write(r'\');
    }
    return result.toString();
  }

  String _applySedTransliteration(String patternSpace, _SedCommand command) {
    final Map<int, int> mapping = <int, int>{
      for (
        int index = 0;
        index < command.transliterateFrom!.runes.length;
        index += 1
      )
        command.transliterateFrom!.runes.elementAt(index): command
            .transliterateTo!
            .runes
            .elementAt(index),
    };
    final StringBuffer buffer = StringBuffer();
    for (final int rune in patternSpace.runes) {
      buffer.writeCharCode(mapping[rune] ?? rune);
    }
    return buffer.toString();
  }

  List<int> _readSedDeferredFile(String path) {
    final File file = File(environment.resolvePath(path));
    try {
      if (!file.existsSync()) {
        return const <int>[];
      }
      return file.readAsBytesSync();
    } on FileSystemException catch (error) {
      throw _SedExecutionException(
        'can\'t read $path: ${_fileErrorMessage(error)}',
      );
    }
  }

  void _writeSedPatternSpaceFile({
    required String path,
    required String patternSpace,
    required Set<String> initializedWriteFiles,
  }) {
    final String resolvedPath = environment.resolvePath(path);
    final File file = File(resolvedPath);
    try {
      if (!initializedWriteFiles.contains(resolvedPath)) {
        file.writeAsBytesSync(const <int>[], mode: FileMode.write);
        initializedWriteFiles.add(resolvedPath);
      }
      file.writeAsBytesSync(
        _sedLineChunk(patternSpace),
        mode: FileMode.append,
        flush: true,
      );
    } on FileSystemException catch (error) {
      throw _SedExecutionException(
        'can\'t write $path: ${_fileErrorMessage(error)}',
      );
    }
  }

  List<int> _sedLineChunk(String text) => utf8.encode('$text\n');

  String _firstPatternSpaceLine(String patternSpace) {
    final int newlineIndex = patternSpace.indexOf('\n');
    if (newlineIndex == -1) {
      return patternSpace;
    }
    return patternSpace.substring(0, newlineIndex);
  }

  String _formatSedList(String patternSpace) {
    final List<String> tokens = <String>[
      for (final int rune in patternSpace.runes) _formatSedListRune(rune),
      r'$',
    ];
    int remainingLength = 0;
    for (final String token in tokens) {
      remainingLength += token.length;
    }

    final StringBuffer buffer = StringBuffer();
    int index = 0;
    while (index < tokens.length) {
      final int limit = remainingLength > 60 ? 59 : 60;
      int lineLength = 0;
      while (index < tokens.length) {
        final String token = tokens[index];
        if (lineLength > 0 && lineLength + token.length > limit) {
          break;
        }
        buffer.write(token);
        lineLength += token.length;
        remainingLength -= token.length;
        index += 1;
      }
      if (index < tokens.length) {
        buffer.write('\\\n');
      }
    }
    return buffer.toString();
  }

  String _formatSedListRune(int rune) {
    return switch (rune) {
      7 => r'\a',
      8 => r'\b',
      9 => r'\t',
      10 => r'\n',
      11 => r'\v',
      12 => r'\f',
      13 => r'\r',
      92 => r'\\',
      _ when rune >= 32 && rune <= 126 => String.fromCharCode(rune),
      _ => '\\${rune.toRadixString(8).padLeft(3, '0')}',
    };
  }

  void _writeSedText(BytesBuilder builder, String text) {
    builder.add(utf8.encode(text));
    builder.addByte(10);
  }

  Future<DashExecutionResult> _runFunction(
    FunctionDefinition function,
    List<String> arguments, {
    required Map<String, String> temporaryVariables,
  }) async {
    final Map<String, String> previousVariables = temporaryVariables.isEmpty
        ? const <String, String>{}
        : environment.snapshot();
    final List<String> previousPositionalParameters = environment
        .positionalParametersSnapshot();

    if (temporaryVariables.isNotEmpty) {
      temporaryVariables.forEach(environment.setVariable);
    }
    environment.setPositionalParameters(arguments);
    environment.pushLocalFrame();
    final int previousFunctionDepth = _functionDepth;
    _functionDepth = previousFunctionDepth + 1;
    _callStack.add(function.name);

    try {
      final DashExecutionResult result = await executeProgram(function.body);
      final DashExecutionResult normalized = result.shouldReturn
          ? DashExecutionResult(
              exitCode: result.exitCode,
              stdoutBytes: result.stdoutBytes,
              stderrBytes: result.stderrBytes,
              outputChunks: result.orderedOutputChunks,
              shouldExit: result.shouldExit,
              suppressesErrexit: result.suppressesErrexit,
              loopControl: result.loopControl,
              loopControlLevels: result.loopControlLevels,
            )
          : result;
      return _appendReturnTrap(normalized);
    } finally {
      _callStack.removeLast();
      _functionDepth = previousFunctionDepth;
      environment.popLocalFrame();
      if (temporaryVariables.isNotEmpty) {
        for (final String name in temporaryVariables.keys) {
          final String? previousValue = previousVariables[name];
          if (previousVariables.containsKey(name)) {
            environment.setVariable(name, previousValue!);
          } else {
            environment.unsetVariable(name);
          }
        }
      }
      environment.setPositionalParameters(previousPositionalParameters);
    }
  }

  Future<DashExecutionResult> _appendReturnTrap(
    DashExecutionResult result,
  ) async {
    final DashExecutionResult? trapResult = await _runNamedTrap(
      'RETURN',
      previousExitCode: result.exitCode,
    );
    if (trapResult == null) {
      return result;
    }

    final _OutputAccumulator output = _OutputAccumulator()
      ..addResult(result)
      ..addResult(trapResult);
    if (trapResult.hasPendingControlFlow) {
      return _aggregateResult(output, trapResult);
    }

    return output.build(
      exitCode: result.exitCode,
      shouldExit: result.shouldExit,
      shouldReturn: result.shouldReturn,
      suppressesErrexit: result.suppressesErrexit,
      loopControl: result.loopControl,
      loopControlLevels: result.loopControlLevels,
    );
  }

  Future<DashExecutionResult?> _maybeRunErrTrap(
    DashExecutionResult result,
  ) async {
    if (result.exitCode == 0 ||
        result.suppressesErrexit ||
        result.shouldExit ||
        result.shouldReturn ||
        result.hasLoopControl) {
      return null;
    }

    return _runNamedTrap('ERR', previousExitCode: result.exitCode);
  }

  Future<DashExecutionResult?> _runNamedTrap(
    String name, {
    required int previousExitCode,
  }) async {
    final String? action = environment.trapAction(name);
    if (action == null || _activeTrapNames.contains(name)) {
      return null;
    }

    _activeTrapNames.add(name);
    environment.setLastExitCode(previousExitCode);
    try {
      final Program program = _parseProgram(action);
      return await executeProgram(program, respectErrexit: false);
    } finally {
      _activeTrapNames.remove(name);
      environment.setLastExitCode(previousExitCode);
    }
  }

  Future<DashExecutionResult?> runConfiguredTrap(
    String name, {
    int? previousExitCode,
  }) {
    return _runNamedTrap(
      name,
      previousExitCode:
          previousExitCode ?? int.tryParse(environment['?'] ?? '0') ?? 0,
    );
  }

  Future<DashExecutionResult> _executeExecBuiltin(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
    required Map<String, String> temporaryVariables,
  }) async {
    if (arguments.isEmpty) {
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    final String name = arguments.first;
    final List<String> commandArguments = arguments
        .skip(1)
        .toList(growable: false);
    final FunctionDefinition? function = environment.functionNamed(name);
    final DashExecutionResult? builtinResult = function == null
        ? await _runBuiltin(
            name,
            commandArguments,
            argumentItems: commandArguments
                .map<_PreparedArgumentItem>(_PreparedWordArgument.new)
                .toList(growable: false),
            stdinDescriptor: stdinDescriptor,
            descriptors: descriptors,
            temporaryVariables: temporaryVariables,
          )
        : null;
    final DashExecutionResult result = function != null
        ? await _runFunction(
            function,
            commandArguments,
            temporaryVariables: temporaryVariables,
          )
        : builtinResult ??
              await _runExternalCommand(
                name,
                commandArguments,
                stdinDescriptor: stdinDescriptor,
                descriptors: descriptors,
                temporaryVariables: temporaryVariables,
              );

    return DashExecutionResult(
      exitCode: result.exitCode,
      stdoutBytes: result.stdoutBytes,
      stderrBytes: result.stderrBytes,
      outputChunks: result.orderedOutputChunks,
      shouldExit: true,
      shouldReturn: result.shouldReturn,
      suppressesErrexit: result.suppressesErrexit,
      loopControl: result.loopControl,
      loopControlLevels: result.loopControlLevels,
    );
  }

  Future<Process> _startProcess(
    String executable,
    List<String> arguments, {
    required Map<String, String> temporaryVariables,
  }) async {
    final String resolvedExecutable =
        _resolveCommandPathForExecution(
          executable,
          temporaryVariables: temporaryVariables,
        ) ??
        executable;
    final Map<String, String> processEnvironment = environment
        .buildProcessEnvironment(overlay: temporaryVariables);
    if (environment.umaskValue == 0x12) {
      return Process.start(
        resolvedExecutable,
        arguments,
        workingDirectory: environment.workingDirectory.path,
        environment: processEnvironment,
        runInShell: false,
      );
    }

    return Process.start(
      'sh',
      <String>[
        '-c',
        'umask "\$1"; shift; exec "\$@"',
        'sh',
        _formatUmaskNumeric(environment.umaskValue),
        resolvedExecutable,
        ...arguments,
      ],
      workingDirectory: environment.workingDirectory.path,
      environment: processEnvironment,
      runInShell: false,
    );
  }

  Future<_StartedExternalProcess> _startExternalProcess(
    String executable,
    List<String> arguments, {
    required Map<int, _RuntimeFileDescriptor> descriptors,
    required Map<String, String> temporaryVariables,
  }) async {
    final List<MapEntry<int, _RuntimeFileDescriptor>> extraDescriptors =
        descriptors.entries
            .where(
              (MapEntry<int, _RuntimeFileDescriptor> entry) => entry.key > 2,
            )
            .toList(growable: false)
          ..sort((left, right) => left.key.compareTo(right.key));
    if (extraDescriptors.isEmpty) {
      return _StartedExternalProcess(
        await _startProcess(
          executable,
          arguments,
          temporaryVariables: temporaryVariables,
        ),
      );
    }

    final _ExternalDescriptorMaterialization materialization =
        await _materializeExternalDescriptors(extraDescriptors, descriptors);
    final List<String> scriptLines = <String>[
      for (
        int index = 1;
        index <= materialization.setupArguments.length;
        index += 1
      )
        '${_externalDescriptorArgumentVariable(index)}="\$${index}"',
      for (final _MaterializedExternalDescriptor descriptor
          in materialization.descriptors)
        descriptor.setupLine(_externalDescriptorArgumentReference),
      'shift ${materialization.setupArguments.length}',
      '"\$@"',
      r'status=$?',
      for (final _MaterializedExternalDescriptor descriptor
          in materialization.descriptors)
        if (descriptor.captureLine(_externalDescriptorArgumentReference)
            case final String captureLine)
          captureLine,
      'exit \$status',
    ];

    try {
      final Process process = await _startProcess('sh', <String>[
        '-c',
        scriptLines.join('; '),
        'sh',
        ...materialization.setupArguments,
        executable,
        ...arguments,
      ], temporaryVariables: temporaryVariables);
      final List<Future<void>> bridgeTasks = materialization.bridgeTasks
          .map((_ExternalDescriptorBridgeTask task) => task.start())
          .toList(growable: false);
      return _StartedExternalProcess(
        process,
        bridgeTasks: bridgeTasks,
        finalizeCallback: materialization.finalize,
        cleanupCallback: materialization.cleanup,
      );
    } catch (_) {
      await materialization.cleanup();
      rethrow;
    }
  }

  Future<_ExternalDescriptorMaterialization> _materializeExternalDescriptors(
    List<MapEntry<int, _RuntimeFileDescriptor>> extraDescriptors,
    Map<int, _RuntimeFileDescriptor> allDescriptors,
  ) async {
    final Directory tempDir = await Directory.systemTemp.createTemp('dash-fd-');
    final List<String> setupArguments = <String>[];
    final List<_MaterializedExternalDescriptor> descriptors =
        <_MaterializedExternalDescriptor>[];
    final List<_ExternalDescriptorBridgeTask> bridgeTasks =
        <_ExternalDescriptorBridgeTask>[];
    final List<Future<List<int>> Function()> reconciliationActions =
        <Future<List<int>> Function()>[];
    final Map<_RuntimeFileDescriptor, int> sharedDescriptors =
        <_RuntimeFileDescriptor, int>{};

    try {
      for (final MapEntry<int, _RuntimeFileDescriptor> entry
          in extraDescriptors) {
        final int? stdioDuplicateTarget =
            _duplicateExternalStandardDescriptorTarget(
              entry.value,
              allDescriptors,
            );
        if (stdioDuplicateTarget != null) {
          descriptors.add(
            _MaterializedExternalDescriptor.duplicate(
              fileDescriptor: entry.key,
              duplicateTarget: stdioDuplicateTarget,
              inputDuplicate: entry.value.readable,
            ),
          );
          continue;
        }

        if (entry.value.kind != _RuntimeFileDescriptorKind.closed &&
            sharedDescriptors.containsKey(entry.value)) {
          descriptors.add(
            _MaterializedExternalDescriptor.duplicate(
              fileDescriptor: entry.key,
              duplicateTarget: sharedDescriptors[entry.value]!,
              inputDuplicate: entry.value.readable,
            ),
          );
          continue;
        }

        sharedDescriptors[entry.value] = entry.key;
        descriptors.add(
          await _materializeExternalDescriptor(
            entry.key,
            entry.value,
            tempDir: tempDir,
            setupArguments: setupArguments,
            bridgeTasks: bridgeTasks,
            reconciliationActions: reconciliationActions,
          ),
        );
      }
    } catch (_) {
      try {
        await tempDir.delete(recursive: true);
      } on FileSystemException {
        // Ignore best-effort cleanup failures during materialization errors.
      }
      rethrow;
    }

    return _ExternalDescriptorMaterialization(
      descriptors: descriptors,
      setupArguments: setupArguments,
      bridgeTasks: bridgeTasks,
      finalize: () async {
        final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
        for (final Future<List<int>> Function() action
            in reconciliationActions) {
          stderrBuilder.add(await action());
        }
        return stderrBuilder.takeBytes();
      },
      cleanup: () async {
        for (final _ExternalDescriptorBridgeTask task in bridgeTasks) {
          await task.cleanup();
        }
        try {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        } on FileSystemException {
          // Ignore external descriptor cleanup failures.
        }
      },
    );
  }

  int? _duplicateExternalStandardDescriptorTarget(
    _RuntimeFileDescriptor descriptor,
    Map<int, _RuntimeFileDescriptor> allDescriptors,
  ) {
    for (final int fileDescriptor in const <int>[0, 1, 2]) {
      if (identical(allDescriptors[fileDescriptor], descriptor)) {
        return fileDescriptor;
      }
    }
    return null;
  }

  Future<_MaterializedExternalDescriptor> _materializeExternalDescriptor(
    int fileDescriptor,
    _RuntimeFileDescriptor descriptor, {
    required Directory tempDir,
    required List<String> setupArguments,
    required List<_ExternalDescriptorBridgeTask> bridgeTasks,
    required List<Future<List<int>> Function()> reconciliationActions,
  }) async {
    switch (descriptor.kind) {
      case _RuntimeFileDescriptorKind.closed:
        return _MaterializedExternalDescriptor.close(fileDescriptor);
      case _RuntimeFileDescriptorKind.inputBytes:
        final String path = '${tempDir.path}/fd_$fileDescriptor.in';
        await File(
          path,
        ).writeAsBytes(descriptor.inputBytes ?? const <int>[], flush: true);
        return _MaterializedExternalDescriptor.read(
          fileDescriptor: fileDescriptor,
          argumentIndex: _addExternalDescriptorArgument(setupArguments, path),
        );
      case _RuntimeFileDescriptorKind.sink:
        if (descriptor.targetPath != null) {
          return _MaterializedExternalDescriptor.write(
            fileDescriptor: fileDescriptor,
            argumentIndex: _addExternalDescriptorArgument(
              setupArguments,
              descriptor.targetPath!,
            ),
          );
        }

        final String path = '${tempDir.path}/fd_$fileDescriptor.out';
        await File(path).writeAsBytes(const <int>[], flush: true);
        reconciliationActions.add(() async {
          try {
            final List<int> bytes = await File(path).readAsBytes();
            if (bytes.isEmpty) {
              return const <int>[];
            }
            descriptor.sink!.add(bytes);
            await descriptor.sink!.flush();
            return const <int>[];
          } on FileSystemException catch (error) {
            return _redirectionErrorMessage(path, _fileErrorMessage(error));
          }
        });
        return _MaterializedExternalDescriptor.write(
          fileDescriptor: fileDescriptor,
          argumentIndex: _addExternalDescriptorArgument(setupArguments, path),
        );
      case _RuntimeFileDescriptorKind.virtualPipe:
        final String path = '${tempDir.path}/fd_$fileDescriptor.pipe';
        final String? fifoError = await _createNamedPipe(path);
        if (fifoError != null) {
          throw _ExternalProcessStartFailure(
            _redirectionErrorMessage(path, fifoError),
          );
        }

        if (descriptor.virtualPipeMode == _VirtualPipeMode.reader) {
          bridgeTasks.add(
            _ExternalDescriptorBridgeTask(
              start: () async {
                final IOSink sink = File(path).openWrite();
                try {
                  await _pipeDescriptorToSink(descriptor, sink);
                } on FileSystemException {
                  await sink.close();
                }
              },
            ),
          );
          return _MaterializedExternalDescriptor.read(
            fileDescriptor: fileDescriptor,
            argumentIndex: _addExternalDescriptorArgument(setupArguments, path),
          );
        }

        bridgeTasks.add(
          _ExternalDescriptorBridgeTask(
            start: () async {
              try {
                await for (final List<int> chunk in File(path).openRead()) {
                  if (chunk.isNotEmpty) {
                    await descriptor.virtualPipe!.write(chunk);
                  }
                }
              } finally {
                await descriptor.virtualPipe!.closeWriter();
              }
            },
          ),
        );
        return _MaterializedExternalDescriptor.write(
          fileDescriptor: fileDescriptor,
          argumentIndex: _addExternalDescriptorArgument(setupArguments, path),
        );
      case _RuntimeFileDescriptorKind.resource:
        final DashFileDescriptorResource resource = descriptor.resource!;
        switch (resource.kind) {
          case DashFileDescriptorResourceKind.stdoutStream:
            return _MaterializedExternalDescriptor.duplicate(
              fileDescriptor: fileDescriptor,
              duplicateTarget: 1,
              inputDuplicate: false,
            );
          case DashFileDescriptorResourceKind.stderrStream:
            return _MaterializedExternalDescriptor.duplicate(
              fileDescriptor: fileDescriptor,
              duplicateTarget: 2,
              inputDuplicate: false,
            );
          case DashFileDescriptorResourceKind.file:
            if (resource.path == null) {
              throw _ExternalProcessStartFailure(
                _badFileDescriptorMessage('$fileDescriptor'),
              );
            }

            if (await _pathIsNamedPipe(resource.path!)) {
              final _ExternalDescriptorSetupMode mode =
                  resource.readable && resource.writable
                  ? _ExternalDescriptorSetupMode.readWrite
                  : resource.readable
                  ? _ExternalDescriptorSetupMode.read
                  : resource.appendWrites
                  ? _ExternalDescriptorSetupMode.append
                  : _ExternalDescriptorSetupMode.write;
              return _MaterializedExternalDescriptor(
                fileDescriptor: fileDescriptor,
                mode: mode,
                argumentIndex: _addExternalDescriptorArgument(
                  setupArguments,
                  resource.path!,
                ),
              );
            }

            final List<int> initialViewBytes = await _readExternalFileViewBytes(
              resource,
              fromCurrentPosition: !resource.appendWrites,
            );
            final String backingPath = '${tempDir.path}/fd_$fileDescriptor.bin';
            await File(backingPath).writeAsBytes(initialViewBytes, flush: true);
            final int backingArgumentIndex = _addExternalDescriptorArgument(
              setupArguments,
              backingPath,
            );
            int? captureArgumentIndex;
            if (resource.readable) {
              captureArgumentIndex = _addExternalDescriptorArgument(
                setupArguments,
                '${tempDir.path}/fd_$fileDescriptor.capture',
              );
            }
            reconciliationActions.add(
              () => _reconcileExternalMaterializedFileDescriptor(
                resource,
                backingPath: backingPath,
                initialViewBytes: initialViewBytes,
                baseOffset: resource.appendWrites ? 0 : resource.position,
                capturePath: captureArgumentIndex == null
                    ? null
                    : setupArguments[captureArgumentIndex - 1],
              ),
            );
            return _MaterializedExternalDescriptor(
              fileDescriptor: fileDescriptor,
              mode: resource.readable && resource.writable
                  ? _ExternalDescriptorSetupMode.readWrite
                  : resource.readable
                  ? _ExternalDescriptorSetupMode.read
                  : resource.appendWrites
                  ? _ExternalDescriptorSetupMode.append
                  : _ExternalDescriptorSetupMode.write,
              argumentIndex: backingArgumentIndex,
              captureArgumentIndex: captureArgumentIndex,
            );
        }
    }
  }

  int _addExternalDescriptorArgument(
    List<String> setupArguments,
    String value,
  ) {
    setupArguments.add(value);
    return setupArguments.length;
  }

  String _externalDescriptorArgumentVariable(int index) =>
      '__dash_fd_arg_$index';

  String _externalDescriptorArgumentReference(int index) =>
      '"\${${_externalDescriptorArgumentVariable(index)}}"';

  Future<List<int>> _readExternalFileViewBytes(
    DashFileDescriptorResource resource, {
    required bool fromCurrentPosition,
  }) async {
    final File file = File(resource.path!);
    final List<int> bytes = await file.exists()
        ? await file.readAsBytes()
        : const <int>[];
    if (!fromCurrentPosition) {
      return bytes;
    }

    final int start = resource.position > bytes.length
        ? bytes.length
        : resource.position;
    return bytes.sublist(start);
  }

  Future<List<int>> _reconcileExternalMaterializedFileDescriptor(
    DashFileDescriptorResource resource, {
    required String backingPath,
    required List<int> initialViewBytes,
    required int baseOffset,
    required String? capturePath,
  }) async {
    try {
      final File backingFile = File(backingPath);
      final List<int> finalViewBytes = await backingFile.exists()
          ? await backingFile.readAsBytes()
          : const <int>[];
      if (resource.writable) {
        final int resultingLength = resource.appendWrites
            ? finalViewBytes.length
            : (baseOffset + finalViewBytes.length);
        final int? limitBytes = _fileSizeLimitBytes();
        if (limitBytes != null && resultingLength > limitBytes) {
          return _fileSizeLimitError(resource.displayTarget ?? resource.path!);
        }
      }

      if (resource.writable) {
        final File targetFile = File(resource.path!);
        if (resource.appendWrites) {
          await targetFile.writeAsBytes(
            finalViewBytes,
            mode: FileMode.write,
            flush: true,
          );
        } else {
          final List<int> existing = await targetFile.exists()
              ? await targetFile.readAsBytes()
              : const <int>[];
          final int end = baseOffset + finalViewBytes.length;
          final Uint8List merged = Uint8List(
            end > existing.length ? end : existing.length,
          );
          if (existing.isNotEmpty) {
            merged.setRange(0, existing.length, existing);
          }
          if (finalViewBytes.isNotEmpty) {
            merged.setRange(baseOffset, end, finalViewBytes);
          }
          await targetFile.writeAsBytes(
            merged,
            mode: FileMode.write,
            flush: true,
          );
        }
      }

      if (resource.readable && capturePath != null) {
        final File captureFile = File(capturePath);
        final int remainingLength = await captureFile.exists()
            ? await captureFile.length()
            : 0;
        final int relativePosition = finalViewBytes.length - remainingLength;
        resource.position =
            baseOffset +
            (relativePosition < 0
                ? 0
                : relativePosition > finalViewBytes.length
                ? finalViewBytes.length
                : relativePosition);
      } else if (resource.appendWrites) {
        resource.position = finalViewBytes.length;
      } else if (resource.writable) {
        resource.position =
            baseOffset +
            _inferMaterializedWriteOnlyPosition(
              initialViewBytes,
              finalViewBytes,
            );
      }
      return const <int>[];
    } on FileSystemException catch (error) {
      return _redirectionErrorMessage(
        resource.displayTarget ?? resource.path!,
        _fileErrorMessage(error),
      );
    }
  }

  int _inferMaterializedWriteOnlyPosition(
    List<int> initialViewBytes,
    List<int> finalViewBytes,
  ) {
    if (finalViewBytes.length > initialViewBytes.length) {
      return finalViewBytes.length;
    }

    int commonSuffixLength = 0;
    while (commonSuffixLength < initialViewBytes.length &&
        commonSuffixLength < finalViewBytes.length &&
        initialViewBytes[initialViewBytes.length - commonSuffixLength - 1] ==
            finalViewBytes[finalViewBytes.length - commonSuffixLength - 1]) {
      commonSuffixLength += 1;
    }
    final int inferred = finalViewBytes.length - commonSuffixLength;
    return inferred < 0 ? 0 : inferred;
  }

  Future<DashExecutionResult> _runExternalCommand(
    String executable,
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
    required Map<String, String> temporaryVariables,
  }) async {
    return _measureChildTime(() async {
      _StartedExternalProcess? startedProcess;
      try {
        startedProcess = await _startExternalProcess(
          executable,
          arguments,
          descriptors: descriptors,
          temporaryVariables: temporaryVariables,
        );
        final Process process = startedProcess.process;
        _registerStartedProcesses(<Process>[process]);

        await _pipeDescriptorToSink(stdinDescriptor, process.stdin);

        final BytesBuilder stdoutBuilder = BytesBuilder(copy: false);
        final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
        final List<_OutputChunk> outputChunks = <_OutputChunk>[];
        final Future<void> stdoutFuture = _collectProcessStream(
          process.stdout,
          _OutputChannel.stdout,
          stdoutBuilder,
          outputChunks,
        );
        final Future<void> stderrFuture = _collectProcessStream(
          process.stderr,
          _OutputChannel.stderr,
          stderrBuilder,
          outputChunks,
        );
        final int exitCode = await process.exitCode;
        await Future.wait<void>(<Future<void>>[stdoutFuture, stderrFuture]);
        final List<int> finalizeStderr = await startedProcess.finalize();

        if (finalizeStderr.isNotEmpty) {
          return DashExecutionResult(
            exitCode: 1,
            stdoutBytes: stdoutBuilder.takeBytes(),
            stderrBytes: _joinStderr(stderrBuilder, finalizeStderr),
            outputChunks: outputChunks,
          );
        }

        return DashExecutionResult(
          exitCode: exitCode,
          stdoutBytes: stdoutBuilder.takeBytes(),
          stderrBytes: stderrBuilder.takeBytes(),
          outputChunks: outputChunks,
        );
      } on _ExternalProcessStartFailure catch (error) {
        return DashExecutionResult(
          exitCode: 1,
          stdoutBytes: const <int>[],
          stderrBytes: error.stderrBytes,
        );
      } on ProcessException {
        return DashExecutionResult(
          exitCode: 127,
          stdoutBytes: const <int>[],
          stderrBytes: utf8.encode('dash: command not found: $executable\n'),
        );
      } finally {
        await startedProcess?.cleanup();
      }
    });
  }

  Future<DashExecutionResult> _runExternalCommandRouted(
    String executable,
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
    required Map<String, String> temporaryVariables,
    required _RuntimeFileDescriptor stdoutDescriptor,
    required _RuntimeFileDescriptor stderrDescriptor,
  }) async {
    return _measureChildTime(() async {
      _StartedExternalProcess? startedProcess;
      try {
        startedProcess = await _startExternalProcess(
          executable,
          arguments,
          descriptors: descriptors,
          temporaryVariables: temporaryVariables,
        );
        final Process process = startedProcess.process;
        _registerStartedProcesses(<Process>[process]);

        await _pipeDescriptorToSink(stdinDescriptor, process.stdin);

        final BytesBuilder stdoutBuilder = BytesBuilder(copy: false);
        final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
        final List<_OutputChunk> outputChunks = <_OutputChunk>[];
        final Future<_OutputWriteFailure?> stdoutFuture =
            _streamProcessToDescriptor(
              stream: process.stdout,
              descriptor: stdoutDescriptor,
              fileDescriptor: 1,
              stdoutBuilder: stdoutBuilder,
              stderrBuilder: stderrBuilder,
              routedChunks: outputChunks,
              onSinkError: () {
                process.kill();
              },
            );
        final Future<_OutputWriteFailure?> stderrFuture =
            _streamProcessToDescriptor(
              stream: process.stderr,
              descriptor: stderrDescriptor,
              fileDescriptor: 2,
              stdoutBuilder: stdoutBuilder,
              stderrBuilder: stderrBuilder,
              routedChunks: outputChunks,
              onSinkError: () {
                process.kill();
              },
            );
        final int exitCode = await process.exitCode;
        final _OutputWriteFailure? stdoutFailure = await stdoutFuture;
        final _OutputWriteFailure? stderrFailure = await stderrFuture;
        final List<int> finalizeStderr = await startedProcess.finalize();
        final _OutputWriteFailure? failure = stdoutFailure ?? stderrFailure;

        if (failure != null || finalizeStderr.isNotEmpty) {
          return DashExecutionResult(
            exitCode: 1,
            stdoutBytes: stdoutBuilder.takeBytes(),
            stderrBytes: _joinStderr(stderrBuilder, <int>[
              ...?failure?.stderrBytes,
              ...finalizeStderr,
            ]),
            outputChunks: outputChunks,
          );
        }

        return DashExecutionResult(
          exitCode: exitCode,
          stdoutBytes: stdoutBuilder.takeBytes(),
          stderrBytes: stderrBuilder.takeBytes(),
          outputChunks: outputChunks,
        );
      } on _ExternalProcessStartFailure catch (error) {
        return DashExecutionResult(
          exitCode: 1,
          stdoutBytes: const <int>[],
          stderrBytes: error.stderrBytes,
        );
      } on ProcessException {
        return DashExecutionResult(
          exitCode: 127,
          stdoutBytes: const <int>[],
          stderrBytes: utf8.encode('dash: command not found: $executable\n'),
        );
      } finally {
        await startedProcess?.cleanup();
      }
    });
  }

  void _registerStartedProcesses(List<Process> processes) {
    if (processes.isEmpty || _processRegistrar == null) {
      return;
    }

    _processRegistrar(List<Process>.unmodifiable(processes));
  }

  Future<_RedirectionApplicationResult> _applyPreparedRedirections(
    List<_PreparedRedirection> redirections, {
    required _RuntimeFileDescriptor inheritedStdinDescriptor,
  }) async {
    final Map<int, _RuntimeFileDescriptor> descriptors =
        <int, _RuntimeFileDescriptor>{
          0: inheritedStdinDescriptor,
          1: _defaultStdoutDescriptor,
          2: _defaultStderrDescriptor,
        };

    environment.allocatedFileDescriptorsSnapshot().forEach((
      int fd,
      DashFileDescriptorResource resource,
    ) {
      descriptors[fd] = _RuntimeFileDescriptor.resource(resource);
    });

    for (final _PreparedRedirection redirection in redirections) {
      if (redirection.allocatesPersistentDescriptor &&
          (redirection.type == RedirectionType.duplicateInput ||
              redirection.type == RedirectionType.duplicateOutput) &&
          redirection.duplicateTarget == '-') {
        final int? existingFileDescriptor = _resolveAllocatedDescriptorNumber(
          redirection.allocatedFileDescriptorName!,
        );
        if (existingFileDescriptor == null) {
          return _RedirectionApplicationFailure(
            _badFileDescriptorMessage(redirection.allocatedFileDescriptorName!),
          );
        }

        environment.closeAllocatedFileDescriptor(existingFileDescriptor);
        descriptors.remove(existingFileDescriptor);
        continue;
      }

      final _RuntimeFileDescriptor resolvedDescriptor;
      switch (redirection.type) {
        case RedirectionType.input:
          if (redirection.path == null || redirection.path!.isEmpty) {
            return _RedirectionApplicationFailure(
              _redirectionErrorMessage(
                redirection.displayTarget,
                'No such file or directory',
              ),
            );
          }

          final _FileDescriptorResourceOpenResult resourceResult =
              await _openFileDescriptorResource(
                path: redirection.path!,
                displayTarget: redirection.displayTarget,
                readable: true,
                writable: false,
              );
          if (resourceResult case _FileDescriptorResourceOpenFailure(
            :final stderrBytes,
          )) {
            return _RedirectionApplicationFailure(stderrBytes);
          }

          resolvedDescriptor = _RuntimeFileDescriptor.resource(
            (resourceResult as _FileDescriptorResourceOpenSuccess).resource,
          );
        case RedirectionType.readWrite:
          if (redirection.path == null || redirection.path!.isEmpty) {
            return _RedirectionApplicationFailure(
              _redirectionErrorMessage(
                redirection.displayTarget,
                'No such file or directory',
              ),
            );
          }

          final _FileDescriptorResourceOpenResult resourceResult =
              await _openFileDescriptorResource(
                path: redirection.path!,
                displayTarget: redirection.displayTarget,
                readable: true,
                writable: true,
              );
          if (resourceResult case _FileDescriptorResourceOpenFailure(
            :final stderrBytes,
          )) {
            return _RedirectionApplicationFailure(stderrBytes);
          }
          resolvedDescriptor = _RuntimeFileDescriptor.resource(
            (resourceResult as _FileDescriptorResourceOpenSuccess).resource,
          );
        case RedirectionType.duplicateInput:
          final String target = redirection.duplicateTarget ?? '';
          if (target == '-') {
            resolvedDescriptor = const _RuntimeFileDescriptor.closed();
            break;
          }

          final int? sourceDescriptor = _parseDuplicateFileDescriptor(target);
          if (sourceDescriptor == null) {
            return _RedirectionApplicationFailure(
              _badFileDescriptorMessage(target),
            );
          }

          final _RuntimeFileDescriptor? sourceState =
              descriptors[sourceDescriptor];
          if (sourceState == null ||
              !sourceState.readable ||
              sourceState.kind == _RuntimeFileDescriptorKind.closed) {
            return _RedirectionApplicationFailure(
              _badFileDescriptorMessage(target),
            );
          }

          resolvedDescriptor = sourceState;
        case RedirectionType.hereDocument:
        case RedirectionType.hereString:
          resolvedDescriptor = _RuntimeFileDescriptor.inputBytes(
            redirection.inputBytes ?? const <int>[],
          );
        case RedirectionType.output:
        case RedirectionType.clobberOutput:
        case RedirectionType.append:
          if (redirection.path == null || redirection.path!.isEmpty) {
            return _RedirectionApplicationFailure(
              _redirectionErrorMessage(
                redirection.displayTarget,
                'No such file or directory',
              ),
            );
          }

          final _FileDescriptorResourceOpenResult resourceResult =
              await _openFileDescriptorResource(
                path: redirection.path!,
                displayTarget: redirection.displayTarget,
                readable: false,
                writable: true,
                appendWrites: redirection.type == RedirectionType.append,
                respectNoclobber: redirection.type == RedirectionType.output,
              );
          if (resourceResult case _FileDescriptorResourceOpenFailure(
            :final stderrBytes,
          )) {
            return _RedirectionApplicationFailure(stderrBytes);
          }

          resolvedDescriptor = _RuntimeFileDescriptor.resource(
            (resourceResult as _FileDescriptorResourceOpenSuccess).resource,
          );
        case RedirectionType.outputAndError:
        case RedirectionType.appendOutputAndError:
          if (redirection.path == null || redirection.path!.isEmpty) {
            return _RedirectionApplicationFailure(
              _redirectionErrorMessage(
                redirection.displayTarget,
                'No such file or directory',
              ),
            );
          }

          final _FileDescriptorResourceOpenResult resourceResult =
              await _openFileDescriptorResource(
                path: redirection.path!,
                displayTarget: redirection.displayTarget,
                readable: false,
                writable: true,
                appendWrites:
                    redirection.type == RedirectionType.appendOutputAndError,
                respectNoclobber:
                    redirection.type == RedirectionType.outputAndError,
              );
          if (resourceResult case _FileDescriptorResourceOpenFailure(
            :final stderrBytes,
          )) {
            return _RedirectionApplicationFailure(stderrBytes);
          }

          resolvedDescriptor = _RuntimeFileDescriptor.resource(
            (resourceResult as _FileDescriptorResourceOpenSuccess).resource,
          );
        case RedirectionType.duplicateOutput:
          final String target = redirection.duplicateTarget ?? '';
          if (target == '-') {
            resolvedDescriptor = const _RuntimeFileDescriptor.closed();
            break;
          }

          final int? sourceDescriptor = _parseDuplicateFileDescriptor(target);
          if (sourceDescriptor == null) {
            return _RedirectionApplicationFailure(
              _badFileDescriptorMessage(target),
            );
          }

          final _RuntimeFileDescriptor? sourceState =
              descriptors[sourceDescriptor];
          if (sourceState == null ||
              !sourceState.writable ||
              sourceState.kind == _RuntimeFileDescriptorKind.inputBytes ||
              sourceState.kind == _RuntimeFileDescriptorKind.closed) {
            return _RedirectionApplicationFailure(
              _badFileDescriptorMessage(target),
            );
          }

          resolvedDescriptor = sourceState;
      }

      if (redirection.allocatesPersistentDescriptor) {
        if (resolvedDescriptor.kind != _RuntimeFileDescriptorKind.resource) {
          return _RedirectionApplicationFailure(
            utf8.encode(
              'dash: ${redirection.allocatedFileDescriptorName}: unsupported descriptor allocation source\n',
            ),
          );
        }

        final int? previousFileDescriptor = _resolveAllocatedDescriptorNumber(
          redirection.allocatedFileDescriptorName!,
        );
        if (previousFileDescriptor != null) {
          environment.closeAllocatedFileDescriptor(previousFileDescriptor);
          descriptors.remove(previousFileDescriptor);
        }

        if (!_canAllocateManagedFileDescriptors(1)) {
          return _RedirectionApplicationFailure(
            utf8.encode(
              'dash: ${redirection.allocatedFileDescriptorName}: too many open file descriptors\n',
            ),
          );
        }

        final int allocatedFileDescriptor = environment.allocateFileDescriptor(
          resolvedDescriptor.resource!,
        );
        environment.setVariable(
          redirection.allocatedFileDescriptorName!,
          '$allocatedFileDescriptor',
          exported: false,
        );
        descriptors[allocatedFileDescriptor] = resolvedDescriptor;
        continue;
      }

      if (redirection.type == RedirectionType.outputAndError ||
          redirection.type == RedirectionType.appendOutputAndError) {
        descriptors[1] = resolvedDescriptor;
        descriptors[2] = resolvedDescriptor;
        continue;
      }

      descriptors[redirection.fileDescriptor] = resolvedDescriptor;
    }

    final _RuntimeFileDescriptor stdinDescriptor =
        descriptors[0] ?? const _RuntimeFileDescriptor.closed();
    if (!stdinDescriptor.readable &&
        stdinDescriptor.kind != _RuntimeFileDescriptorKind.closed) {
      return _RedirectionApplicationFailure(_badFileDescriptorMessage('0'));
    }

    final _RuntimeFileDescriptor stdoutDescriptor =
        descriptors[1] ?? const _RuntimeFileDescriptor.closed();
    if (stdoutDescriptor.kind == _RuntimeFileDescriptorKind.inputBytes ||
        (stdoutDescriptor.kind == _RuntimeFileDescriptorKind.resource &&
            !stdoutDescriptor.resource!.writable)) {
      return _RedirectionApplicationFailure(_badFileDescriptorMessage('1'));
    }

    final _RuntimeFileDescriptor stderrDescriptor =
        descriptors[2] ?? const _RuntimeFileDescriptor.closed();
    if (stderrDescriptor.kind == _RuntimeFileDescriptorKind.inputBytes ||
        (stderrDescriptor.kind == _RuntimeFileDescriptorKind.resource &&
            !stderrDescriptor.resource!.writable)) {
      return _RedirectionApplicationFailure(_badFileDescriptorMessage('2'));
    }

    return _RedirectionApplicationSuccess(
      descriptors: Map<int, _RuntimeFileDescriptor>.unmodifiable(descriptors),
      stdinDescriptor: stdinDescriptor,
      stdoutDescriptor: stdoutDescriptor,
      stderrDescriptor: stderrDescriptor,
    );
  }

  Future<_OutputRoutingResult> _routeCommandOutput({
    required List<_OutputChunk> outputChunks,
    required _RuntimeFileDescriptor stdoutDescriptor,
    required _RuntimeFileDescriptor stderrDescriptor,
  }) async {
    final BytesBuilder stdoutBuilder = BytesBuilder(copy: false);
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    final List<_OutputChunk> routedChunks = <_OutputChunk>[];

    for (final _OutputChunk chunk in outputChunks) {
      final _OutputWriteFailure? failure = await _deliverRoutedBytes(
        descriptor: chunk.channel == _OutputChannel.stdout
            ? stdoutDescriptor
            : stderrDescriptor,
        fileDescriptor: chunk.channel == _OutputChannel.stdout ? 1 : 2,
        bytes: chunk.bytes,
        stdoutBuilder: stdoutBuilder,
        stderrBuilder: stderrBuilder,
        routedChunks: routedChunks,
      );
      if (failure != null) {
        return _OutputRoutingResult(
          stdoutBytes: const <int>[],
          stderrBytes: const <int>[],
          outputChunks: const <_OutputChunk>[],
          failure: failure,
        );
      }
    }

    return _OutputRoutingResult(
      stdoutBytes: stdoutBuilder.takeBytes(),
      stderrBytes: stderrBuilder.takeBytes(),
      outputChunks: routedChunks,
    );
  }

  Future<_OutputWriteFailure?> _deliverRoutedBytes({
    required _RuntimeFileDescriptor descriptor,
    required int fileDescriptor,
    required List<int> bytes,
    required BytesBuilder stdoutBuilder,
    required BytesBuilder stderrBuilder,
    required List<_OutputChunk> routedChunks,
  }) async {
    switch (descriptor.kind) {
      case _RuntimeFileDescriptorKind.inputBytes:
        return _OutputWriteFailure(
          _badFileDescriptorMessage('$fileDescriptor'),
        );
      case _RuntimeFileDescriptorKind.closed:
        return null;
      case _RuntimeFileDescriptorKind.sink:
        if (descriptor.sink != null) {
          descriptor.sink!.add(bytes);
          return null;
        }
        if (descriptor.targetPath == null) {
          return _OutputWriteFailure(
            _badFileDescriptorMessage('$fileDescriptor'),
          );
        }
        return await _writeNamedPipeBytes(descriptor.targetPath!, bytes);
      case _RuntimeFileDescriptorKind.virtualPipe:
        if (descriptor.virtualPipeMode != _VirtualPipeMode.writer) {
          return _OutputWriteFailure(
            _badFileDescriptorMessage('$fileDescriptor'),
          );
        }
        await descriptor.virtualPipe!.write(bytes);
        return null;
      case _RuntimeFileDescriptorKind.resource:
        switch (descriptor.resource!.kind) {
          case DashFileDescriptorResourceKind.stdoutStream:
            if (bytes.isNotEmpty) {
              stdoutBuilder.add(bytes);
              routedChunks.add(_OutputChunk.stdout(bytes));
            }
            return null;
          case DashFileDescriptorResourceKind.stderrStream:
            if (bytes.isNotEmpty) {
              stderrBuilder.add(bytes);
              routedChunks.add(_OutputChunk.stderr(bytes));
            }
            return null;
          case DashFileDescriptorResourceKind.file:
            return _writeFileDescriptorResource(descriptor.resource!, bytes);
        }
    }
  }

  int? _resolveAllocatedDescriptorNumber(String variableName) {
    final String? value = environment[variableName];
    final int? fileDescriptor = value == null ? null : int.tryParse(value);
    if (fileDescriptor == null ||
        environment.allocatedFileDescriptor(fileDescriptor) == null) {
      return null;
    }

    return fileDescriptor;
  }

  Future<_DescriptorReadResult> _readDescriptorBytes(
    int fileDescriptor,
    _RuntimeFileDescriptor descriptor,
  ) async {
    switch (descriptor.kind) {
      case _RuntimeFileDescriptorKind.closed:
        return const _DescriptorReadSuccess(<int>[]);
      case _RuntimeFileDescriptorKind.inputBytes:
        return _DescriptorReadSuccess(descriptor.inputBytes ?? const <int>[]);
      case _RuntimeFileDescriptorKind.sink:
        return _DescriptorReadFailure(
          _badFileDescriptorMessage('$fileDescriptor'),
        );
      case _RuntimeFileDescriptorKind.virtualPipe:
        if (descriptor.virtualPipeMode != _VirtualPipeMode.reader) {
          return _DescriptorReadFailure(
            _badFileDescriptorMessage('$fileDescriptor'),
          );
        }
        return _DescriptorReadSuccess(
          await descriptor.virtualPipe!.readAllBytes(),
        );
      case _RuntimeFileDescriptorKind.resource:
        final DashFileDescriptorResource resource = descriptor.resource!;
        if (!resource.readable ||
            resource.kind != DashFileDescriptorResourceKind.file) {
          return _DescriptorReadFailure(
            _badFileDescriptorMessage('$fileDescriptor'),
          );
        }

        try {
          if (await _pathIsNamedPipe(resource.path!)) {
            final Process process = await _startProcess('cat', <String>[
              resource.path!,
            ], temporaryVariables: const <String, String>{});
            _registerStartedProcesses(<Process>[process]);
            final Future<List<int>> stdoutFuture = _readStream(process.stdout);
            final Future<List<int>> stderrFuture = _readStream(process.stderr);
            final int exitCode = await process.exitCode;
            final List<int> stdoutBytes = await stdoutFuture;
            final List<int> stderrBytes = await stderrFuture;
            if (exitCode != 0) {
              return _DescriptorReadFailure(
                stderrBytes.isEmpty
                    ? _redirectionErrorMessage(
                        resource.displayTarget!,
                        'broken pipe',
                      )
                    : stderrBytes,
              );
            }
            return _DescriptorReadSuccess(stdoutBytes);
          }
          final List<int> bytes = await File(resource.path!).readAsBytes();
          final int start = resource.position > bytes.length
              ? bytes.length
              : resource.position;
          resource.position = bytes.length;
          return _DescriptorReadSuccess(bytes.sublist(start));
        } on FileSystemException catch (error) {
          return _DescriptorReadFailure(
            _redirectionErrorMessage(
              resource.displayTarget!,
              _fileErrorMessage(error),
            ),
          );
        }
    }
  }

  Future<_DescriptorLineReadResult> _readDescriptorLine(
    int fileDescriptor,
    _RuntimeFileDescriptor descriptor,
  ) async {
    switch (descriptor.kind) {
      case _RuntimeFileDescriptorKind.closed:
        return const _DescriptorLineReadSuccess(null);
      case _RuntimeFileDescriptorKind.inputBytes:
        return _DescriptorLineReadSuccess(
          _consumeLineFromInputBytes(descriptor.inputBytes ?? const <int>[]),
        );
      case _RuntimeFileDescriptorKind.sink:
        return _DescriptorLineReadFailure(
          _badFileDescriptorMessage('$fileDescriptor'),
        );
      case _RuntimeFileDescriptorKind.virtualPipe:
        if (descriptor.virtualPipeMode != _VirtualPipeMode.reader) {
          return _DescriptorLineReadFailure(
            _badFileDescriptorMessage('$fileDescriptor'),
          );
        }
        return _DescriptorLineReadSuccess(
          await descriptor.virtualPipe!.readLine(),
        );
      case _RuntimeFileDescriptorKind.resource:
        final DashFileDescriptorResource resource = descriptor.resource!;
        if (!resource.readable ||
            resource.kind != DashFileDescriptorResourceKind.file) {
          return _DescriptorLineReadFailure(
            _badFileDescriptorMessage('$fileDescriptor'),
          );
        }

        try {
          if (await _pathIsNamedPipe(resource.path!)) {
            return _DescriptorLineReadSuccess(
              await _readNamedPipeLine(resource.path!),
            );
          }

          final List<int> bytes = await File(resource.path!).readAsBytes();
          if (resource.position >= bytes.length) {
            return const _DescriptorLineReadSuccess(null);
          }
          int end = resource.position;
          while (end < bytes.length && bytes[end] != 10 && bytes[end] != 13) {
            end += 1;
          }
          final List<int> lineBytes = bytes.sublist(resource.position, end);
          if (end < bytes.length) {
            if (bytes[end] == 13 &&
                end + 1 < bytes.length &&
                bytes[end + 1] == 10) {
              resource.position = end + 2;
            } else {
              resource.position = end + 1;
            }
          } else {
            resource.position = end;
          }
          return _DescriptorLineReadSuccess(utf8.decode(lineBytes));
        } on FileSystemException catch (error) {
          return _DescriptorLineReadFailure(
            _redirectionErrorMessage(
              resource.displayTarget!,
              _fileErrorMessage(error),
            ),
          );
        }
    }
  }

  String? _consumeLineFromInputBytes(List<int> bytes) {
    if (bytes.isEmpty) {
      return null;
    }

    int end = 0;
    while (end < bytes.length && bytes[end] != 10 && bytes[end] != 13) {
      end += 1;
    }

    final List<int> lineBytes = bytes.sublist(0, end);
    if (end >= bytes.length) {
      bytes.clear();
    } else if (bytes[end] == 13 &&
        end + 1 < bytes.length &&
        bytes[end + 1] == 10) {
      bytes.removeRange(0, end + 2);
    } else {
      bytes.removeRange(0, end + 1);
    }

    return utf8.decode(lineBytes);
  }

  Future<String?> _readNamedPipeLine(String path) async {
    final StreamIterator<List<int>> iterator = StreamIterator(
      File(path).openRead(),
    );
    final BytesBuilder builder = BytesBuilder(copy: false);
    try {
      while (await iterator.moveNext()) {
        final List<int> chunk = iterator.current;
        if (chunk.isEmpty) {
          continue;
        }
        final int newlineIndex = chunk.indexOf(10);
        final int carriageIndex = chunk.indexOf(13);
        int lineEnd = -1;
        if (newlineIndex != -1 &&
            (carriageIndex == -1 || newlineIndex < carriageIndex)) {
          lineEnd = newlineIndex;
        } else if (carriageIndex != -1) {
          lineEnd = carriageIndex;
        }

        if (lineEnd == -1) {
          builder.add(chunk);
          continue;
        }

        if (lineEnd > 0) {
          builder.add(chunk.sublist(0, lineEnd));
        }
        return utf8.decode(builder.takeBytes());
      }
      final List<int> bytes = builder.takeBytes();
      if (bytes.isEmpty) {
        return null;
      }
      return utf8.decode(bytes);
    } finally {
      await iterator.cancel();
    }
  }

  Future<_OutputWriteFailure?> _writeFileDescriptorResource(
    DashFileDescriptorResource resource,
    List<int> bytes,
  ) async {
    if (bytes.isEmpty) {
      return null;
    }

    if (!resource.writable ||
        resource.kind != DashFileDescriptorResourceKind.file) {
      return _OutputWriteFailure(_badFileDescriptorMessage('?'));
    }

    try {
      final File file = File(resource.path!);
      if (await _pathIsNamedPipe(resource.path!)) {
        return _writeNamedPipeBytes(resource.path!, bytes);
      }
      if (resource.appendWrites) {
        final int newLength = (await file.length()) + bytes.length;
        final int? limitBytes = _fileSizeLimitBytes();
        if (limitBytes != null && newLength > limitBytes) {
          return _OutputWriteFailure(
            _fileSizeLimitError(resource.displayTarget ?? resource.path!),
          );
        }
        await file.writeAsBytes(bytes, mode: FileMode.append, flush: true);
        resource.position = await file.length();
        return null;
      }

      final List<int> existing = await file.exists()
          ? await file.readAsBytes()
          : const <int>[];
      final int start = resource.position;
      final int end = start + bytes.length;
      final Uint8List merged = Uint8List(
        end > existing.length ? end : existing.length,
      );
      final int? limitBytes = _fileSizeLimitBytes();
      if (limitBytes != null && merged.length > limitBytes) {
        return _OutputWriteFailure(
          _fileSizeLimitError(resource.displayTarget ?? resource.path!),
        );
      }
      if (existing.isNotEmpty) {
        merged.setRange(0, existing.length, existing);
      }
      merged.setRange(start, end, bytes);
      await file.writeAsBytes(merged, mode: FileMode.write, flush: true);
      resource.position = end;
      return null;
    } on FileSystemException catch (error) {
      return _OutputWriteFailure(
        _redirectionErrorMessage(
          resource.displayTarget!,
          _fileErrorMessage(error),
        ),
      );
    }
  }

  Future<_FileDescriptorResourceOpenResult> _openFileDescriptorResource({
    required String path,
    required String displayTarget,
    required bool readable,
    required bool writable,
    bool appendWrites = false,
    bool respectNoclobber = false,
  }) async {
    final File file = File(path);

    try {
      if (!writable) {
        final RandomAccessFile handle = await file.open();
        await handle.close();
      } else if (readable) {
        final RandomAccessFile handle = await file.open(mode: FileMode.append);
        await handle.close();
      } else {
        if (respectNoclobber &&
            environment.shellOptionEnabled('noclobber') &&
            file.existsSync()) {
          return _FileDescriptorResourceOpenFailure(
            _redirectionErrorMessage(
              displayTarget,
              'cannot overwrite existing file',
            ),
          );
        }

        final RandomAccessFile handle = await file.open(
          mode: appendWrites ? FileMode.append : FileMode.write,
        );
        await handle.close();
      }
    } on FileSystemException catch (error) {
      return _FileDescriptorResourceOpenFailure(
        _redirectionErrorMessage(displayTarget, _fileErrorMessage(error)),
      );
    }

    int position = 0;
    if (appendWrites) {
      try {
        position = await file.length();
      } on FileSystemException catch (error) {
        return _FileDescriptorResourceOpenFailure(
          _redirectionErrorMessage(displayTarget, _fileErrorMessage(error)),
        );
      }
    }

    return _FileDescriptorResourceOpenSuccess(
      DashFileDescriptorResource.file(
        path: path,
        displayTarget: displayTarget,
        readable: readable,
        writable: writable,
        appendWrites: appendWrites,
        position: position,
      ),
    );
  }

  int? _parseDuplicateFileDescriptor(String value) => int.tryParse(value);

  bool _isImplementedBuiltinName(String name) =>
      _builtinNames.contains(name) ||
      (externalBuiltins?.isRegistered(name) ?? false);

  bool _isBuiltinName(String name) =>
      (_builtinNames.contains(name) && _sessionState.builtinEnabled(name)) ||
      (externalBuiltins?.isRegistered(name) ?? false);

  bool _isInternalToolName(String name) => _internalToolNames.contains(name);

  bool _isSpecialBuiltinName(String name) {
    if (!_isBuiltinName(name)) {
      return false;
    }

    switch (name) {
      case ':':
      case '.':
      case 'break':
      case 'continue':
      case 'declare':
      case 'eval':
      case 'exec':
      case 'export':
      case 'exit':
      case 'local':
      case 'return':
      case 'set':
      case 'shift':
      case 'source':
      case 'trap':
      case 'unset':
        return true;
      default:
        return false;
    }
  }

  Future<_RedirectionValidationResult> _validateStreamablePipelineRedirections(
    List<_PreparedCommand> commands,
  ) async {
    for (final _PreparedCommand command in commands) {
      for (final _PreparedRedirection redirection in command.redirections) {
        try {
          switch (redirection.type) {
            case RedirectionType.input:
              if (redirection.path == null || redirection.path!.isEmpty) {
                return _RedirectionValidationFailure(
                  _redirectionErrorMessage(
                    redirection.displayTarget,
                    'No such file or directory',
                  ),
                );
              }
              final RandomAccessFile handle = await File(
                redirection.path!,
              ).open();
              await handle.close();
            case RedirectionType.output:
            case RedirectionType.clobberOutput:
            case RedirectionType.append:
              if (redirection.path == null || redirection.path!.isEmpty) {
                return _RedirectionValidationFailure(
                  _redirectionErrorMessage(
                    redirection.displayTarget,
                    'No such file or directory',
                  ),
                );
              }
              if (environment.shellOptionEnabled('noclobber') &&
                  redirection.type == RedirectionType.output &&
                  File(redirection.path!).existsSync()) {
                return _RedirectionValidationFailure(
                  _redirectionErrorMessage(
                    redirection.displayTarget,
                    'cannot overwrite existing file',
                  ),
                );
              }
              final RandomAccessFile handle = await File(
                redirection.path!,
              ).open(mode: redirection.fileMode);
              await handle.close();
            case RedirectionType.readWrite:
            case RedirectionType.duplicateInput:
            case RedirectionType.duplicateOutput:
            case RedirectionType.outputAndError:
            case RedirectionType.appendOutputAndError:
            case RedirectionType.hereDocument:
            case RedirectionType.hereString:
              return _RedirectionValidationFailure(
                _redirectionErrorMessage(
                  redirection.displayTarget,
                  'Unsupported streaming redirection',
                ),
              );
          }
        } on FileSystemException catch (error) {
          return _RedirectionValidationFailure(
            _redirectionErrorMessage(
              redirection.displayTarget,
              _fileErrorMessage(error),
            ),
          );
        }
      }
    }

    return const _RedirectionValidationSuccess();
  }

  Future<List<int>> _readStream(Stream<List<int>> stream) async {
    final BytesBuilder builder = BytesBuilder(copy: false);
    await for (final List<int> chunk in stream) {
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<_OutputWriteFailure?> _streamProcessToDescriptor({
    required Stream<List<int>> stream,
    required _RuntimeFileDescriptor descriptor,
    required int fileDescriptor,
    required BytesBuilder stdoutBuilder,
    required BytesBuilder stderrBuilder,
    required List<_OutputChunk> routedChunks,
    void Function()? onSinkError,
  }) async {
    if (descriptor.kind == _RuntimeFileDescriptorKind.sink) {
      if (descriptor.targetPath != null) {
        await _writeProcessStreamToNamedPipe(
          stream,
          descriptor.targetPath!,
          onError: onSinkError,
        );
      } else {
        await _writeProcessStreamToSink(
          stream,
          descriptor.sink!,
          onError: onSinkError,
        );
      }
      return null;
    }
    if (descriptor.kind == _RuntimeFileDescriptorKind.virtualPipe) {
      try {
        await for (final List<int> chunk in stream) {
          if (chunk.isNotEmpty) {
            await descriptor.virtualPipe!.write(Uint8List.fromList(chunk));
          }
        }
      } finally {
        await descriptor.virtualPipe!.closeWriter();
      }
      return null;
    }

    await for (final List<int> chunk in stream) {
      if (chunk.isEmpty) {
        continue;
      }

      final List<int> bytes = Uint8List.fromList(chunk);
      final _OutputWriteFailure? failure = await _deliverRoutedBytes(
        descriptor: descriptor,
        fileDescriptor: fileDescriptor,
        bytes: bytes,
        stdoutBuilder: stdoutBuilder,
        stderrBuilder: stderrBuilder,
        routedChunks: routedChunks,
      );
      if (failure != null) {
        return failure;
      }
    }

    return null;
  }

  Future<void> _writeProcessStreamToSink(
    Stream<List<int>> stream,
    IOSink sink, {
    void Function()? onError,
  }) async {
    try {
      await for (final List<int> chunk in stream) {
        if (chunk.isNotEmpty) {
          sink.add(chunk);
          await sink.flush();
        }
      }
    } catch (_) {
      onError?.call();
    }
  }

  Future<void> _writeProcessStreamToNamedPipe(
    Stream<List<int>> stream,
    String path, {
    void Function()? onError,
  }) async {
    Process? bridge;
    try {
      bridge = await _startProcess('sh', <String>[
        r'-c',
        r'cat > "$1"',
        'sh',
        path,
      ], temporaryVariables: const <String, String>{});
      _registerStartedProcesses(<Process>[bridge]);
      bool completedPiping = false;
      unawaited(
        bridge.exitCode.then((_) {
          if (!completedPiping) {
            onError?.call();
          }
        }),
      );
      await stream.pipe(bridge.stdin);
      completedPiping = true;
      final int exitCode = await bridge.exitCode;
      if (exitCode != 0) {
        onError?.call();
      }
    } catch (_) {
      onError?.call();
      bridge?.kill();
    }
  }

  Future<_OutputWriteFailure?> _writeNamedPipeBytes(
    String path,
    List<int> bytes,
  ) async {
    if (bytes.isEmpty) {
      return null;
    }

    Process? bridge;
    try {
      bridge = await _startProcess('sh', <String>[
        r'-c',
        r'cat > "$1"',
        'sh',
        path,
      ], temporaryVariables: const <String, String>{});
      _registerStartedProcesses(<Process>[bridge]);
      bridge.stdin.add(bytes);
      await bridge.stdin.close();
      final int exitCode = await bridge.exitCode;
      if (exitCode == 0) {
        return null;
      }
      return _OutputWriteFailure(_redirectionErrorMessage(path, 'broken pipe'));
    } catch (_) {
      bridge?.kill();
      return _OutputWriteFailure(_redirectionErrorMessage(path, 'broken pipe'));
    }
  }

  Future<void> _pipeDescriptorToSink(
    _RuntimeFileDescriptor descriptor,
    IOSink sink,
  ) async {
    switch (descriptor.kind) {
      case _RuntimeFileDescriptorKind.closed:
        await sink.close();
      case _RuntimeFileDescriptorKind.sink:
        await sink.close();
      case _RuntimeFileDescriptorKind.inputBytes:
        final List<int> bytes = descriptor.inputBytes ?? const <int>[];
        if (bytes.isNotEmpty) {
          sink.add(bytes);
        }
        await sink.close();
      case _RuntimeFileDescriptorKind.virtualPipe:
        if (descriptor.virtualPipeMode != _VirtualPipeMode.reader) {
          await sink.close();
          return;
        }
        await descriptor.virtualPipe!.pipeToSink(sink);
      case _RuntimeFileDescriptorKind.resource:
        final DashFileDescriptorResource resource = descriptor.resource!;
        if (!resource.readable ||
            resource.kind != DashFileDescriptorResourceKind.file) {
          await sink.close();
          return;
        }
        final File file = File(resource.path!);
        final int start = resource.position;
        await file.openRead(start).pipe(sink);
        if (!await _pathIsNamedPipe(resource.path!)) {
          resource.position = await file.length();
        }
    }
  }

  _RuntimeFileDescriptor _takePendingStdinDescriptor() {
    final _RuntimeFileDescriptor descriptor = _pendingStdinDescriptor;
    _pendingStdinDescriptor = _RuntimeFileDescriptor.inputBytes(<int>[]);
    return descriptor;
  }

  Future<void> _collectProcessStream(
    Stream<List<int>> stream,
    _OutputChannel channel,
    BytesBuilder builder,
    List<_OutputChunk> outputChunks,
  ) async {
    await for (final List<int> chunk in stream) {
      if (chunk.isEmpty) {
        continue;
      }

      final List<int> bytes = Uint8List.fromList(chunk);
      builder.add(bytes);
      outputChunks.add(
        channel == _OutputChannel.stdout
            ? _OutputChunk.stdout(bytes)
            : _OutputChunk.stderr(bytes),
      );
    }
  }

  _BuiltinAssignmentArgument? _parseBuiltinAssignmentArgument(
    String argument, {
    bool allowArrayReference = false,
  }) {
    final int separator = argument.indexOf('=');
    if (separator <= 0) {
      return null;
    }

    final String name = argument.substring(0, separator);
    if (!(allowArrayReference
        ? _isVariableReferenceExpression(name)
        : _isShellVariableName(name))) {
      return null;
    }

    return _BuiltinAssignmentArgument(
      name: name,
      value: argument.substring(separator + 1),
    );
  }

  _TestEvaluation _evaluateTestArguments(
    List<String> arguments, {
    required String commandName,
  }) {
    if (arguments.isEmpty) {
      return const _TestEvaluation(value: false);
    }

    final _TestArgumentCursor cursor = _TestArgumentCursor(arguments);
    try {
      final bool value = _parseTestOrExpression(cursor, commandName);
      if (!cursor.isAtEnd) {
        throw const _TestSyntaxException('too many arguments');
      }

      return _TestEvaluation(value: value);
    } on _TestSyntaxException catch (error) {
      return _TestEvaluation(
        value: false,
        errorMessage: 'dash: $commandName: ${error.message}\n',
      );
    }
  }

  bool _parseTestOrExpression(_TestArgumentCursor cursor, String commandName) {
    bool value = _parseTestAndExpression(cursor, commandName);
    while (cursor.match('-o')) {
      value = _parseTestAndExpression(cursor, commandName) || value;
    }

    return value;
  }

  bool _parseTestAndExpression(_TestArgumentCursor cursor, String commandName) {
    bool value = _parseTestNotExpression(cursor, commandName);
    while (cursor.match('-a')) {
      value = _parseTestNotExpression(cursor, commandName) && value;
    }

    return value;
  }

  bool _parseTestNotExpression(_TestArgumentCursor cursor, String commandName) {
    if (cursor.match('!')) {
      return !_parseTestNotExpression(cursor, commandName);
    }

    return _parseTestPrimary(cursor, commandName);
  }

  bool _parseTestPrimary(_TestArgumentCursor cursor, String commandName) {
    if (cursor.match('(')) {
      final bool value = _parseTestOrExpression(cursor, commandName);
      cursor.consume(')', 'expected ")"');
      return value;
    }

    if (cursor.isAtEnd) {
      throw const _TestSyntaxException('missing argument');
    }

    if (_isTestUnaryOperator(cursor.peek)) {
      final String operator = cursor.advance();
      if (cursor.isAtEnd) {
        throw _TestSyntaxException('missing argument after $operator');
      }

      return _evaluateUnaryTest(operator: operator, operand: cursor.advance());
    }

    final String left = cursor.advance();
    if (!cursor.isAtEnd && _isTestBinaryOperator(cursor.peek)) {
      final String operator = cursor.advance();
      if (cursor.isAtEnd) {
        throw _TestSyntaxException('missing argument after $operator');
      }

      return _evaluateBinaryTest(
        left: left,
        operator: operator,
        right: cursor.advance(),
      );
    }

    return left.isNotEmpty;
  }

  bool _isTestUnaryOperator(String operator) {
    switch (operator) {
      case '-a':
      case '-n':
      case '-z':
      case '-e':
      case '-f':
      case '-d':
      case '-s':
      case '-r':
      case '-w':
      case '-x':
      case '-h':
      case '-L':
      case '-p':
      case '-S':
      case '-b':
      case '-c':
      case '-u':
      case '-g':
      case '-k':
      case '-N':
      case '-O':
      case '-G':
      case '-R':
      case '-v':
      case '-t':
      case '-o':
        return true;
      default:
        return false;
    }
  }

  bool _isTestBinaryOperator(String operator) {
    switch (operator) {
      case '=':
      case '==':
      case '!=':
      case '<':
      case '>':
      case '-eq':
      case '-ne':
      case '-gt':
      case '-ge':
      case '-lt':
      case '-le':
      case '-nt':
      case '-ot':
      case '-ef':
        return true;
      default:
        return false;
    }
  }

  bool _evaluateUnaryTest({required String operator, required String operand}) {
    final String path = environment.resolvePath(operand);
    final FileStat stat = FileStat.statSync(path);

    switch (operator) {
      case '-a':
      case '-e':
        return stat.type != FileSystemEntityType.notFound;
      case '-n':
        return operand.isNotEmpty;
      case '-z':
        return operand.isEmpty;
      case '-f':
        return FileSystemEntity.typeSync(path, followLinks: true) ==
            FileSystemEntityType.file;
      case '-d':
        return FileSystemEntity.typeSync(path, followLinks: true) ==
            FileSystemEntityType.directory;
      case '-s':
        return stat.type != FileSystemEntityType.notFound && stat.size > 0;
      case '-r':
        return _hasModeBits(stat, _readPermissionBits);
      case '-w':
        return _hasModeBits(stat, _writePermissionBits);
      case '-x':
        return _hasModeBits(stat, _executePermissionBits);
      case '-h':
      case '-L':
        return FileSystemEntity.typeSync(path, followLinks: false) ==
            FileSystemEntityType.link;
      case '-p':
        return _hasFileTypeBits(stat, _fifoTypeBits);
      case '-S':
        return _hasFileTypeBits(stat, _socketTypeBits);
      case '-b':
        return _hasFileTypeBits(stat, _blockTypeBits);
      case '-c':
        return _hasFileTypeBits(stat, _characterTypeBits);
      case '-u':
        return _hasModeBits(stat, _setUidBit);
      case '-g':
        return _hasModeBits(stat, _setGidBit);
      case '-k':
        return _hasModeBits(stat, _stickyBit);
      case '-N':
        return stat.type != FileSystemEntityType.notFound &&
            stat.modified.isAfter(stat.accessed);
      case '-O':
        return _fileOwnedByCurrentUser(path);
      case '-G':
        return _fileOwnedByCurrentGroup(path);
      case '-R':
        return _isShellVariableName(operand) && environment.isNameref(operand);
      case '-v':
        if (!_isVariableReferenceExpression(operand)) {
          return _isParameterName(operand) &&
              _resolveParameterValue(operand).isSet;
        }

        final _VariableReference reference = _parseVariableReference(operand)!;
        if (reference.subscript == null) {
          return _resolveParameterValue(reference.name).isSet;
        }

        if (reference.subscript == '@' || reference.subscript == '*') {
          return environment.hasIndexedArrayEntries(reference.name);
        }

        final _VariableReference normalizedReference = _parseVariableReference(
          _normalizeConcreteVariableReference(operand),
        )!;

        return environment.hasIndexedArrayElement(
          normalizedReference.name,
          normalizedReference.subscript!,
        );
      case '-t':
        return _isTerminalDescriptor(int.tryParse(operand));
      case '-o':
        return environment.shellOptionEnabled(operand);
      default:
        throw _TestSyntaxException('invalid unary operator: $operator');
    }
  }

  bool _evaluateBinaryTest({
    required String left,
    required String operator,
    required String right,
  }) {
    switch (operator) {
      case '=':
      case '==':
        return left == right;
      case '!=':
        return left != right;
      case '<':
        return left.compareTo(right) < 0;
      case '>':
        return left.compareTo(right) > 0;
      case '-eq':
      case '-ne':
      case '-gt':
      case '-ge':
      case '-lt':
      case '-le':
        final int? leftValue = int.tryParse(left);
        final int? rightValue = int.tryParse(right);
        if (leftValue == null || rightValue == null) {
          throw const _TestSyntaxException('integer expression expected');
        }

        return switch (operator) {
          '-eq' => leftValue == rightValue,
          '-ne' => leftValue != rightValue,
          '-gt' => leftValue > rightValue,
          '-ge' => leftValue >= rightValue,
          '-lt' => leftValue < rightValue,
          '-le' => leftValue <= rightValue,
          _ => false,
        };
      case '-nt':
      case '-ot':
        final FileStat leftStat = FileStat.statSync(
          environment.resolvePath(left),
        );
        final FileStat rightStat = FileStat.statSync(
          environment.resolvePath(right),
        );
        final bool leftExists = leftStat.type != FileSystemEntityType.notFound;
        final bool rightExists =
            rightStat.type != FileSystemEntityType.notFound;

        return switch (operator) {
          '-nt' =>
            leftExists &&
                (!rightExists || leftStat.modified.isAfter(rightStat.modified)),
          '-ot' =>
            rightExists &&
                (!leftExists || leftStat.modified.isBefore(rightStat.modified)),
          _ => false,
        };
      case '-ef':
        final String leftPath = environment.resolvePath(left);
        final String rightPath = environment.resolvePath(right);
        if (FileStat.statSync(leftPath).type == FileSystemEntityType.notFound ||
            FileStat.statSync(rightPath).type ==
                FileSystemEntityType.notFound) {
          return false;
        }

        try {
          return _resolveSymbolicPath(leftPath) ==
              _resolveSymbolicPath(rightPath);
        } on FileSystemException {
          return false;
        }
      default:
        throw _TestSyntaxException('invalid binary operator: $operator');
    }
  }

  int _normalizeExitCode(int exitCode) => exitCode & 0xFF;

  bool _isDigit(String value) =>
      value.codeUnitAt(0) >= 48 && value.codeUnitAt(0) <= 57;

  bool _isVariableStart(String value) =>
      (value.codeUnitAt(0) >= 65 && value.codeUnitAt(0) <= 90) ||
      (value.codeUnitAt(0) >= 97 && value.codeUnitAt(0) <= 122) ||
      value == '_';

  bool _isVariableBody(String value) =>
      _isVariableStart(value) || _isDigit(value);

  bool _isShellVariableName(String value) =>
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(value);

  bool _isAwkVariableName(String value) => _isShellVariableName(value);

  bool _isVariableReferenceExpression(String value) =>
      _isShellVariableName(value) ||
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]*\[[^\]]+\]$').hasMatch(value);

  _VariableReference? _parseVariableReference(String value) {
    final RegExpMatch? match = RegExp(
      r'^([A-Za-z_][A-Za-z0-9_]*)(?:\[([^\]]+)\])?$',
    ).firstMatch(value);
    if (match == null) {
      return null;
    }

    return _VariableReference(name: match.group(1)!, subscript: match.group(2));
  }

  int _resolvePipelineExitCode(List<int> exitCodes) {
    if (exitCodes.isEmpty) {
      return 0;
    }

    if (!environment.shellOptionEnabled('pipefail')) {
      return exitCodes.last;
    }

    for (int index = exitCodes.length - 1; index >= 0; index -= 1) {
      if (exitCodes[index] != 0) {
        return exitCodes[index];
      }
    }

    return 0;
  }

  String? _resolveSourcePath(String value) {
    final String directPath = environment.resolvePath(value);
    if (File(directPath).existsSync()) {
      return directPath;
    }

    if (value.contains(Platform.pathSeparator) ||
        !environment.shoptOptionEnabled('sourcepath')) {
      return null;
    }

    final String path = environment['PATH'] ?? '';
    if (path.isEmpty) {
      return null;
    }

    final String separator = Platform.isWindows ? ';' : ':';
    for (final String entry in path.split(separator)) {
      if (entry.isEmpty) {
        continue;
      }

      final String resolved = Uri.directory(entry).resolve(value).toFilePath();
      if (File(resolved).existsSync()) {
        return resolved;
      }
    }

    return null;
  }

  _ShellOptionDefinition? _shellOptionDefinitionByName(String name) {
    for (final _ShellOptionDefinition definition in _shellOptionDefinitions) {
      if (definition.name == name) {
        return definition;
      }
    }

    return null;
  }

  _ShellOptionDefinition? _shellOptionDefinitionByShortName(String name) {
    for (final _ShellOptionDefinition definition in _shellOptionDefinitions) {
      if (definition.shortName == name) {
        return definition;
      }
    }

    return null;
  }

  _ShoptOptionDefinition? _shoptOptionDefinitionByName(String name) {
    for (final _ShoptOptionDefinition definition in _shoptOptionDefinitions) {
      if (definition.name == name) {
        return definition;
      }
    }

    return null;
  }

  DashExecutionResult _printExportedVariables() {
    final Map<String, String> variables = environment.snapshot();
    final List<String> names = environment.exportedVariablesSnapshot().toList()
      ..sort();
    final String output = names
        .map(
          (String name) => variables.containsKey(name)
              ? 'export $name=${_shellQuote(variables[name]!)}'
              : 'export $name',
        )
        .join('\n');

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: output.isEmpty ? const <int>[] : utf8.encode('$output\n'),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _printExportedFunctions() {
    final List<String> names = environment.exportedFunctionsSnapshot().toList()
      ..sort();
    final String output = names
        .map((String name) {
          final FunctionDefinition? definition = environment.functionNamed(
            name,
          );
          if (definition == null) {
            return '';
          }

          return '${definition.name}() {${definition.bodySource}}\nexport -f ${definition.name}';
        })
        .where((String definition) => definition.isNotEmpty)
        .join('\n');

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: output.isEmpty ? const <int>[] : utf8.encode('$output\n'),
      stderrBytes: const <int>[],
    );
  }

  String _shellQuote(String value) {
    if (value.isEmpty) {
      return "''";
    }

    if (RegExp(r'^[A-Za-z0-9_./:@%+=,-]+$').hasMatch(value)) {
      return value;
    }

    return "'${value.replaceAll("'", r"'\''")}'";
  }

  DashExecutionResult _printShellOptions({required bool restorable}) {
    final List<String> lines = _shellOptionDefinitions
        .map((final _ShellOptionDefinition definition) {
          final bool enabled = environment.shellOptionEnabled(definition.name);
          if (restorable) {
            return 'set ${enabled ? '-o' : '+o'} ${definition.name}';
          }

          return '${definition.name.padRight(16)} ${enabled ? 'on' : 'off'}';
        })
        .toList(growable: false);

    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _printShoptOptions({
    required bool restorable,
    bool useShellOptions = false,
    List<String>? names,
  }) {
    final Iterable<String> optionNames =
        names ??
        (useShellOptions
            ? _shellOptionDefinitions.map(
                (_ShellOptionDefinition definition) => definition.name,
              )
            : _shoptOptionDefinitions.map(
                (_ShoptOptionDefinition definition) => definition.name,
              ));
    final List<String> sortedNames = optionNames.toList(growable: false);
    if (names == null) {
      sortedNames.sort();
    }
    final List<String> lines = sortedNames
        .map((String name) {
          final bool enabled = useShellOptions
              ? environment.shellOptionEnabled(name)
              : environment.shoptOptionEnabled(name);
          if (restorable) {
            if (useShellOptions) {
              return 'set ${enabled ? '-o' : '+o'} $name';
            }
            return 'shopt ${enabled ? '-s' : '-u'} $name';
          }

          return '${name.padRight(20)} ${enabled ? 'on' : 'off'}';
        })
        .toList(growable: false);
    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  String _defaultSearchPath() {
    if (Platform.isWindows) {
      return environment['PATH'] ?? Platform.environment['PATH'] ?? '';
    }
    return '/usr/bin:/bin';
  }

  String? _resolveCommandPath(String name, {bool useDefaultPath = false}) {
    if (name.isEmpty) {
      return null;
    }

    if (name.contains(Platform.pathSeparator)) {
      final String directPath = environment.resolvePath(name);
      return FileSystemEntity.typeSync(directPath) ==
              FileSystemEntityType.notFound
          ? null
          : directPath;
    }

    if (!useDefaultPath) {
      final String? cachedPath = environment.commandHash(name);
      if (cachedPath != null) {
        if (FileSystemEntity.typeSync(cachedPath) !=
            FileSystemEntityType.notFound) {
          return cachedPath;
        }
        environment.removeCommandHash(name);
      }
    }

    final String path = useDefaultPath
        ? _defaultSearchPath()
        : (environment['PATH'] ?? '');
    if (path.isEmpty) {
      return null;
    }

    final String separator = Platform.isWindows ? ';' : ':';
    for (final String entry in path.split(separator)) {
      if (entry.isEmpty) {
        continue;
      }
      final String resolved = Uri.directory(entry).resolve(name).toFilePath();
      if (FileSystemEntity.typeSync(resolved) !=
          FileSystemEntityType.notFound) {
        if (!useDefaultPath && environment.shellOptionEnabled('hashall')) {
          environment.setCommandHash(name, resolved);
        }
        return resolved;
      }
    }

    return null;
  }

  String? _resolveCommandPathForExecution(
    String name, {
    required Map<String, String> temporaryVariables,
  }) {
    if (name.isEmpty) {
      return null;
    }

    if (name.contains(Platform.pathSeparator)) {
      final String directPath = environment.resolvePath(name);
      return FileSystemEntity.typeSync(directPath) ==
              FileSystemEntityType.notFound
          ? null
          : directPath;
    }

    if (!temporaryVariables.containsKey('PATH')) {
      final String? cachedPath = environment.commandHash(name);
      if (cachedPath != null) {
        if (FileSystemEntity.typeSync(cachedPath) !=
            FileSystemEntityType.notFound) {
          return cachedPath;
        }
        environment.removeCommandHash(name);
      }
    }

    final String path =
        temporaryVariables['PATH'] ?? (environment['PATH'] ?? '');
    if (path.isEmpty) {
      return null;
    }

    final String separator = Platform.isWindows ? ';' : ':';
    for (final String entry in path.split(separator)) {
      if (entry.isEmpty) {
        continue;
      }
      final String resolved = Uri.directory(entry).resolve(name).toFilePath();
      if (FileSystemEntity.typeSync(resolved) !=
          FileSystemEntityType.notFound) {
        if (!temporaryVariables.containsKey('PATH') &&
            environment.shellOptionEnabled('hashall')) {
          environment.setCommandHash(name, resolved);
        }
        return resolved;
      }
    }

    return null;
  }

  bool _isReservedWord(String name) => const <String>{
    '!',
    'case',
    'coproc',
    'do',
    'done',
    'elif',
    'else',
    'esac',
    'fi',
    'for',
    'function',
    'if',
    'in',
    'select',
    'then',
    'time',
    'until',
    'while',
    '{',
    '}',
  }.contains(name);

  List<_CommandLookupResult> _lookupCommands(
    String name, {
    bool includeFunctions = true,
    bool useDefaultPath = false,
  }) {
    final List<_CommandLookupResult> results = <_CommandLookupResult>[];
    final String? alias = environment.aliasValue(name);
    if (alias != null) {
      results.add(_CommandLookupResult.alias(alias));
    }
    if (_isReservedWord(name)) {
      results.add(const _CommandLookupResult.keyword());
    }
    if (includeFunctions && environment.functionNamed(name) != null) {
      results.add(const _CommandLookupResult.function());
    }
    if (_isBuiltinName(name)) {
      results.add(const _CommandLookupResult.builtin());
    }
    if (_isInternalToolName(name)) {
      results.add(const _CommandLookupResult.internal());
    }
    final String? path = _resolveCommandPath(
      name,
      useDefaultPath: useDefaultPath,
    );
    if (path != null) {
      results.add(_CommandLookupResult.file(path));
    }
    return results;
  }

  _CommandLookupResult? _lookupCommand(
    String name, {
    bool includeFunctions = true,
    bool useDefaultPath = false,
  }) {
    final List<_CommandLookupResult> results = _lookupCommands(
      name,
      includeFunctions: includeFunctions,
      useDefaultPath: useDefaultPath,
    );
    return results.isEmpty ? null : results.first;
  }

  String _commandShortDescription(_CommandLookupResult result) {
    return switch (result.kind) {
      _CommandLookupKind.alias => 'alias',
      _CommandLookupKind.keyword => 'keyword',
      _CommandLookupKind.function => 'function',
      _CommandLookupKind.builtin => 'builtin',
      _CommandLookupKind.internal => 'internal',
      _CommandLookupKind.file => 'file',
    };
  }

  String _commandVerboseDescription(String name, _CommandLookupResult result) {
    return switch (result.kind) {
      _CommandLookupKind.alias => '$name is aliased to `${result.value}`',
      _CommandLookupKind.keyword => '$name is a shell keyword',
      _CommandLookupKind.function => '$name is a function',
      _CommandLookupKind.builtin => '$name is a shell builtin',
      _CommandLookupKind.internal => '$name is a dash internal command',
      _CommandLookupKind.file => '$name is ${result.path}',
    };
  }

  String _commandTerseDescription(String name, _CommandLookupResult result) {
    return switch (result.kind) {
      _CommandLookupKind.alias => _formatAliasDefinition(
        name,
        result.value ?? '',
      ),
      _CommandLookupKind.file => result.path ?? name,
      _ => name,
    };
  }

  bool _hasModeBits(FileStat stat, int bits) =>
      stat.type != FileSystemEntityType.notFound && (stat.mode & bits) != 0;

  bool _hasFileTypeBits(FileStat stat, int bits) =>
      stat.type != FileSystemEntityType.notFound &&
      (stat.mode & _fileTypeMask) == bits;

  bool _isTerminalDescriptor(int? descriptor) {
    switch (descriptor) {
      case 0:
        return stdin.hasTerminal;
      case 1:
        return stdout.hasTerminal;
      case 2:
        return stderr.hasTerminal;
      default:
        return false;
    }
  }

  String _resolveSymbolicPath(String path) {
    switch (FileSystemEntity.typeSync(path, followLinks: false)) {
      case FileSystemEntityType.directory:
        return Directory(path).resolveSymbolicLinksSync();
      case FileSystemEntityType.link:
        return Link(path).resolveSymbolicLinksSync();
      case FileSystemEntityType.file:
        return File(path).resolveSymbolicLinksSync();
      case FileSystemEntityType.notFound:
        throw const FileSystemException('Path does not exist');
    }

    throw const FileSystemException('Unsupported filesystem entity');
  }

  bool _fileOwnedByCurrentUser(String path) {
    final _FileOwnerIds? ownerIds = _fileOwnerIds(path);
    final int? userId = _currentEffectiveUserId();
    return ownerIds != null && userId != null && ownerIds.userId == userId;
  }

  bool _fileOwnedByCurrentGroup(String path) {
    final _FileOwnerIds? ownerIds = _fileOwnerIds(path);
    final int? groupId = _currentEffectiveGroupId();
    return ownerIds != null && groupId != null && ownerIds.groupId == groupId;
  }

  int? _currentEffectiveUserId() => _readIdValue('-u');

  int? _currentEffectiveGroupId() => _readIdValue('-g');

  int? _readIdValue(String flag) {
    if (!(Platform.isMacOS || Platform.isLinux)) {
      return null;
    }

    final ProcessResult result = Process.runSync('id', <String>[flag]);
    if (result.exitCode != 0) {
      return null;
    }

    return int.tryParse(result.stdout.toString().trim());
  }

  _FileOwnerIds? _fileOwnerIds(String path) {
    if (!(Platform.isMacOS || Platform.isLinux)) {
      return null;
    }

    final List<String> arguments = Platform.isMacOS
        ? <String>['-f', '%u %g', path]
        : <String>['-c', '%u %g', path];
    final ProcessResult result = Process.runSync('stat', arguments);
    if (result.exitCode != 0) {
      return null;
    }

    final List<String> parts = result.stdout.toString().trim().split(
      RegExp(r'\s+'),
    );
    if (parts.length != 2) {
      return null;
    }

    final int? userId = int.tryParse(parts[0]);
    final int? groupId = int.tryParse(parts[1]);
    if (userId == null || groupId == null) {
      return null;
    }

    return _FileOwnerIds(userId: userId, groupId: groupId);
  }

  Future<T> _measureShellTime<T>(FutureOr<T> Function() action) async {
    final Stopwatch stopwatch = Stopwatch()..start();
    try {
      return await action();
    } finally {
      stopwatch.stop();
      _sessionState.addShellTime(user: stopwatch.elapsed);
    }
  }

  Future<T> _measureChildTime<T>(Future<T> Function() action) async {
    final Stopwatch stopwatch = Stopwatch()..start();
    try {
      return await action();
    } finally {
      stopwatch.stop();
      _sessionState.addChildTime(user: stopwatch.elapsed);
    }
  }

  String? _defaultHistoryFilePath([String? explicitPath]) {
    if (explicitPath != null && explicitPath.isNotEmpty) {
      return environment.resolvePath(explicitPath);
    }

    final String? histfile = environment['HISTFILE'];
    if (histfile != null && histfile.isNotEmpty) {
      return environment.resolvePath(histfile);
    }

    final String? home = environment['HOME'];
    if (home == null || home.isEmpty) {
      return null;
    }
    return environment.resolvePath(_joinPath(home, '.bash_history'));
  }

  String _expandHistoryReferences(String source) {
    final StringBuffer buffer = StringBuffer();
    bool inSingleQuotes = false;
    bool escaped = false;

    for (int index = 0; index < source.length; index += 1) {
      final String char = source[index];
      if (escaped) {
        buffer.write(char);
        escaped = false;
        continue;
      }

      if (char == r'\') {
        buffer.write(char);
        escaped = true;
        continue;
      }

      if (char == "'") {
        inSingleQuotes = !inSingleQuotes;
        buffer.write(char);
        continue;
      }

      if (char != '!' || inSingleQuotes) {
        buffer.write(char);
        continue;
      }

      final _HistoryExpansion? expansion = _matchHistoryExpansion(
        source,
        index,
      );
      if (expansion == null) {
        buffer.write(char);
        continue;
      }

      buffer.write(expansion.value);
      index = expansion.endOffset;
    }

    return buffer.toString();
  }

  _HistoryExpansion? _matchHistoryExpansion(String source, int start) {
    if (start + 1 >= source.length) {
      return null;
    }

    final String next = source[start + 1];
    final List<String> history = _sessionState.historySnapshot();
    if (next == '!') {
      if (history.isEmpty) {
        throw const DashRuntimeException('history expansion failed: !!');
      }
      return _HistoryExpansion(history.last, start + 1);
    }

    if (next == '-') {
      int end = start + 2;
      while (end < source.length && _isDigit(source[end])) {
        end += 1;
      }
      if (end == start + 2) {
        return null;
      }

      final int offset = int.parse(source.substring(start + 2, end));
      final int index = history.length - offset;
      if (index < 0 || index >= history.length) {
        throw DashRuntimeException(
          'history expansion failed: ${source.substring(start, end)}',
        );
      }
      return _HistoryExpansion(history[index], end - 1);
    }

    if (_isDigit(next)) {
      int end = start + 1;
      while (end + 1 < source.length && _isDigit(source[end + 1])) {
        end += 1;
      }
      final int index = int.parse(source.substring(start + 1, end + 1)) - 1;
      if (index < 0 || index >= history.length) {
        throw DashRuntimeException(
          'history expansion failed: ${source.substring(start, end + 1)}',
        );
      }
      return _HistoryExpansion(history[index], end);
    }

    int end = start + 1;
    while (end + 1 < source.length && !_isHistoryBoundary(source[end + 1])) {
      end += 1;
    }

    final String prefix = source.substring(start + 1, end + 1);
    for (int index = history.length - 1; index >= 0; index -= 1) {
      if (history[index].startsWith(prefix)) {
        return _HistoryExpansion(history[index], end);
      }
    }

    throw DashRuntimeException(
      'history expansion failed: ${source.substring(start, end + 1)}',
    );
  }

  bool _isHistoryBoundary(String value) =>
      value == ' ' ||
      value == '\t' ||
      value == '\n' ||
      value == '"' ||
      value == "'";

  _ResolvedHistoryReference? _resolveHistoryReference(
    String spec,
    List<String> history,
  ) {
    if (history.isEmpty) {
      return null;
    }

    final int? numeric = int.tryParse(spec);
    if (numeric != null) {
      final int oneBasedIndex = numeric < 0
          ? history.length + numeric + 1
          : numeric;
      if (oneBasedIndex < 1 || oneBasedIndex > history.length) {
        return null;
      }
      return _ResolvedHistoryReference(
        oneBasedIndex: oneBasedIndex,
        command: history[oneBasedIndex - 1],
      );
    }

    for (int index = history.length - 1; index >= 0; index -= 1) {
      if (history[index].startsWith(spec)) {
        return _ResolvedHistoryReference(
          oneBasedIndex: index + 1,
          command: history[index],
        );
      }
    }

    return null;
  }

  String _formatHistoryEntry(int oneBasedIndex, String entry) {
    return '${oneBasedIndex.toString().padLeft(5)}  $entry';
  }

  String _formatEnableLine(String name, {required bool enabled}) =>
      enabled ? 'enable $name' : 'enable -n $name';

  List<int> _coerceProcessResultBytes(Object? value) {
    if (value is List<int>) {
      return Uint8List.fromList(value);
    }
    return utf8.encode(value?.toString() ?? '');
  }

  DashExecutionResult _builtinEnable(List<String> arguments) {
    bool listAll = false;
    bool disable = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'a':
            listAll = true;
          case 'n':
            disable = true;
          case 'p':
            break;
          default:
            return _builtinUsageError('enable', 'unsupported option: -$option');
        }
      }
      index += 1;
    }

    final List<String> names = arguments.sublist(index);
    if (names.isEmpty) {
      final List<String> builtinNames = _builtinNames.toList()..sort();
      final Iterable<String> selected = listAll
          ? builtinNames
          : disable
          ? builtinNames.where(
              (String name) => !_sessionState.builtinEnabled(name),
            )
          : builtinNames.where(
              (String name) => _sessionState.builtinEnabled(name),
            );
      final String output = selected
          .map(
            (String name) => _formatEnableLine(
              name,
              enabled: _sessionState.builtinEnabled(name),
            ),
          )
          .join('\n');
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: output.isEmpty ? const <int>[] : utf8.encode('$output\n'),
        stderrBytes: const <int>[],
      );
    }

    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    int exitCode = 0;
    for (final String name in names) {
      if (!_isImplementedBuiltinName(name)) {
        exitCode = 1;
        stderrBuilder.add(
          utf8.encode('dash: enable: $name: not a shell builtin\n'),
        );
        continue;
      }
      _sessionState.setBuiltinEnabled(name, !disable);
    }

    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: const <int>[],
      stderrBytes: stderrBuilder.takeBytes(),
    );
  }

  Future<DashExecutionResult> _builtinHistory(List<String> arguments) async {
    bool clear = false;
    int? deleteOffset;
    bool appendFile = false;
    bool readFile = false;
    bool readNewFile = false;
    bool writeFile = false;
    int? listCount;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (int.tryParse(argument) != null && !argument.startsWith('-')) {
        listCount = int.parse(argument);
        index += 1;
        continue;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      int optionIndex = 1;
      while (optionIndex < argument.length) {
        final String option = argument[optionIndex];
        switch (option) {
          case 'c':
            clear = true;
          case 'a':
            appendFile = true;
          case 'n':
            readNewFile = true;
          case 'r':
            readFile = true;
          case 'w':
            writeFile = true;
          case 'p':
            final String preview = _expandHistoryReferences(
              arguments.sublist(index + 1).join(' '),
            );
            return DashExecutionResult(
              exitCode: 0,
              stdoutBytes: preview.isEmpty
                  ? const <int>[]
                  : utf8.encode('$preview\n'),
              stderrBytes: const <int>[],
            );
          case 's':
            final String entry = arguments.sublist(index + 1).join(' ');
            if (entry.isEmpty) {
              return _builtinUsageError('history', 'history entry required');
            }
            _sessionState.addHistoryEntry(entry);
            return const DashExecutionResult(
              exitCode: 0,
              stdoutBytes: <int>[],
              stderrBytes: <int>[],
            );
          case 'd':
            final String offsetArgument;
            if (optionIndex + 1 < argument.length) {
              offsetArgument = argument.substring(optionIndex + 1);
              optionIndex = argument.length;
            } else {
              if (index + 1 >= arguments.length) {
                return _builtinUsageError('history', 'offset required for -d');
              }
              index += 1;
              offsetArgument = arguments[index];
            }
            deleteOffset = int.tryParse(offsetArgument);
            if (deleteOffset == null) {
              return _builtinUsageError('history', 'invalid history offset');
            }
          default:
            return _builtinUsageError(
              'history',
              'unsupported option: -$option',
            );
        }
        optionIndex += 1;
      }
      index += 1;
    }

    final List<String> trailing = arguments.sublist(index);
    if (clear) {
      _sessionState.clearHistory();
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    if (deleteOffset != null) {
      if (!_sessionState.deleteHistoryEntry(deleteOffset)) {
        return _builtinUsageError('history', 'history position out of range');
      }
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    if (appendFile || readFile || readNewFile || writeFile) {
      if (trailing.length > 1) {
        return _builtinUsageError('history', 'too many history file arguments');
      }
      final String? path = _defaultHistoryFilePath(
        trailing.isEmpty ? null : trailing.single,
      );
      if (path == null) {
        return _builtinUsageError('history', 'HISTFILE is not set');
      }

      final File file = File(path);
      if (writeFile || appendFile) {
        await file.parent.create(recursive: true);
      }

      if (writeFile) {
        final List<String> entries = _sessionState.historyEntriesForWrite(path);
        final String data = entries.isEmpty ? '' : '${entries.join('\n')}\n';
        await file.writeAsString(data, flush: true);
        return const DashExecutionResult(
          exitCode: 0,
          stdoutBytes: <int>[],
          stderrBytes: <int>[],
        );
      }

      if (appendFile) {
        final List<String> entries = _sessionState.historyEntriesForAppend(
          path,
        );
        if (entries.isNotEmpty) {
          await file.writeAsString(
            '${entries.join('\n')}\n',
            mode: FileMode.append,
            flush: true,
          );
        } else if (!await file.exists()) {
          await file.create(recursive: true);
        }
        return const DashExecutionResult(
          exitCode: 0,
          stdoutBytes: <int>[],
          stderrBytes: <int>[],
        );
      }

      if (!await file.exists()) {
        return const DashExecutionResult(
          exitCode: 1,
          stdoutBytes: <int>[],
          stderrBytes: <int>[],
        );
      }

      final List<String> entries = await file.readAsLines();
      final List<String> loaded = readNewFile
          ? _sessionState.unreadHistoryEntriesForRead(path, entries)
          : _sessionState.historyEntriesForRead(path, entries);
      _sessionState.addHistoryEntries(loaded);
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    if (trailing.isNotEmpty) {
      if (trailing.length != 1 || int.tryParse(trailing.single) == null) {
        return _builtinUsageError('history', 'unsupported argument');
      }
      listCount = int.parse(trailing.single);
    }

    final List<String> history = _sessionState.historySnapshot();
    final int start = listCount == null || listCount >= history.length
        ? 0
        : history.length - listCount;
    final List<String> lines = <String>[
      for (int entryIndex = start; entryIndex < history.length; entryIndex += 1)
        _formatHistoryEntry(entryIndex + 1, history[entryIndex]),
    ];
    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  Future<DashExecutionResult> _builtinFc(List<String> arguments) async {
    bool listOnly = false;
    bool suppressNumbers = false;
    bool reverseOrder = false;
    bool substitute = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'l':
            listOnly = true;
          case 'n':
            suppressNumbers = true;
          case 'r':
            reverseOrder = true;
          case 's':
            substitute = true;
          default:
            return _builtinUsageError('fc', 'unsupported option: -$option');
        }
      }
      index += 1;
    }

    final List<String> history = _sessionState.historySnapshot();
    if (history.isEmpty) {
      return _builtinUsageError('fc', 'history specification out of range');
    }

    if (substitute) {
      String? replacement;
      if (index < arguments.length && arguments[index].contains('=')) {
        replacement = arguments[index];
        index += 1;
      }
      final String spec = index < arguments.length ? arguments[index] : '-1';
      if (index < arguments.length) {
        index += 1;
      }
      if (index != arguments.length) {
        return _builtinUsageError('fc', 'too many arguments');
      }

      final _ResolvedHistoryReference? resolved = _resolveHistoryReference(
        spec,
        history,
      );
      if (resolved == null) {
        return _builtinUsageError('fc', 'history specification out of range');
      }

      String command = resolved.command;
      if (replacement != null) {
        final int separator = replacement.indexOf('=');
        final String oldValue = replacement.substring(0, separator);
        final String newValue = replacement.substring(separator + 1);
        command = command.replaceFirst(oldValue, newValue);
      }

      _sessionState.addHistoryEntry(command);
      final DashExecutionResult executionResult = await executeProgram(
        _parseProgram(command),
      );
      final List<int> commandBytes = utf8.encode('$command\n');
      return DashExecutionResult.combine(
        <DashExecutionResult>[
          DashExecutionResult(
            exitCode: 0,
            stdoutBytes: const <int>[],
            stderrBytes: commandBytes,
            outputChunks: <_OutputChunk>[_OutputChunk.stderr(commandBytes)],
          ),
          executionResult,
        ],
        exitCode: executionResult.exitCode,
        shouldExit: executionResult.shouldExit,
        shouldReturn: executionResult.shouldReturn,
        suppressesErrexit: executionResult.suppressesErrexit,
        loopControl: executionResult.loopControl,
        loopControlLevels: executionResult.loopControlLevels,
      );
    }

    final String? firstSpec = index < arguments.length
        ? arguments[index]
        : null;
    if (firstSpec != null) {
      index += 1;
    }
    final String? lastSpec = index < arguments.length ? arguments[index] : null;
    if (lastSpec != null) {
      index += 1;
    }
    if (index != arguments.length) {
      return _builtinUsageError('fc', 'too many arguments');
    }

    final List<_ResolvedHistoryReference> selected = _selectFcHistoryEntries(
      history,
      firstSpec: firstSpec,
      lastSpec: lastSpec,
      reverseOrder: reverseOrder,
      defaultToRecentList: listOnly,
    );
    if (selected.isEmpty) {
      return _builtinUsageError('fc', 'history specification out of range');
    }

    if (listOnly) {
      final String output = selected
          .map(
            (_ResolvedHistoryReference entry) => suppressNumbers
                ? '\t ${entry.command}'
                : '${entry.oneBasedIndex}\t ${entry.command}',
          )
          .join('\n');
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: utf8.encode('$output\n'),
        stderrBytes: const <int>[],
      );
    }

    final String editor =
        environment['FCEDIT'] ?? environment['EDITOR'] ?? 'ed';
    final Directory tempDirectory = await Directory.systemTemp.createTemp(
      'dash-fc-',
    );
    final File editFile = File(_joinPath(tempDirectory.path, 'fc.tmp'));
    try {
      final String source = selected
          .map((_ResolvedHistoryReference entry) => entry.command)
          .join('\n');
      await editFile.writeAsString('$source\n', flush: true);
      final ProcessResult editorResult = await Process.run(
        'sh',
        <String>['-c', 'eval "\$1" "\$2"', 'sh', editor, editFile.path],
        workingDirectory: environment.workingDirectory.path,
        environment: environment.buildProcessEnvironment(),
        runInShell: false,
      );
      final List<int> editorStdout = _coerceProcessResultBytes(
        editorResult.stdout,
      );
      final List<int> editorStderr = _coerceProcessResultBytes(
        editorResult.stderr,
      );
      if (editorResult.exitCode != 0) {
        return DashExecutionResult(
          exitCode: editorResult.exitCode,
          stdoutBytes: editorStdout,
          stderrBytes: editorStderr,
        );
      }

      final String editedSource = await editFile.readAsString();
      final String normalizedSource = editedSource.replaceFirst(
        RegExp(r'[\r\n]+$'),
        '',
      );
      if (normalizedSource.isEmpty) {
        return DashExecutionResult(
          exitCode: 0,
          stdoutBytes: editorStdout,
          stderrBytes: editorStderr,
        );
      }

      _sessionState.addHistoryEntry(normalizedSource);
      final DashExecutionResult executionResult = await executeProgram(
        _parseProgram(editedSource),
      );
      return DashExecutionResult.combine(
        <DashExecutionResult>[
          if (editorStdout.isNotEmpty || editorStderr.isNotEmpty)
            DashExecutionResult(
              exitCode: 0,
              stdoutBytes: editorStdout,
              stderrBytes: editorStderr,
            ),
          executionResult,
        ],
        exitCode: executionResult.exitCode,
        shouldExit: executionResult.shouldExit,
        shouldReturn: executionResult.shouldReturn,
        suppressesErrexit: executionResult.suppressesErrexit,
        loopControl: executionResult.loopControl,
        loopControlLevels: executionResult.loopControlLevels,
      );
    } finally {
      try {
        await tempDirectory.delete(recursive: true);
      } catch (_) {}
    }
  }

  List<_ResolvedHistoryReference> _selectFcHistoryEntries(
    List<String> history, {
    String? firstSpec,
    String? lastSpec,
    required bool reverseOrder,
    required bool defaultToRecentList,
  }) {
    if (history.isEmpty) {
      return const <_ResolvedHistoryReference>[];
    }

    final _ResolvedHistoryReference? first = firstSpec == null
        ? _ResolvedHistoryReference(
            oneBasedIndex: defaultToRecentList
                ? (history.length <= 16 ? 1 : history.length - 15)
                : history.length,
            command:
                history[defaultToRecentList
                    ? (history.length <= 16 ? 0 : history.length - 16)
                    : history.length - 1],
          )
        : _resolveHistoryReference(firstSpec, history);
    if (first == null) {
      return const <_ResolvedHistoryReference>[];
    }

    final _ResolvedHistoryReference? last = lastSpec == null
        ? (firstSpec == null && defaultToRecentList
              ? _ResolvedHistoryReference(
                  oneBasedIndex: history.length,
                  command: history.last,
                )
              : first)
        : _resolveHistoryReference(lastSpec, history);
    if (last == null) {
      return const <_ResolvedHistoryReference>[];
    }

    final List<_ResolvedHistoryReference> entries =
        <_ResolvedHistoryReference>[];
    final int step = first.oneBasedIndex <= last.oneBasedIndex ? 1 : -1;
    for (
      int current = first.oneBasedIndex;
      step > 0 ? current <= last.oneBasedIndex : current >= last.oneBasedIndex;
      current += step
    ) {
      entries.add(
        _ResolvedHistoryReference(
          oneBasedIndex: current,
          command: history[current - 1],
        ),
      );
    }
    if (reverseOrder) {
      return entries.reversed.toList(growable: false);
    }
    return entries;
  }

  void _throwIfNounsetViolation(String name, _ResolvedParameterValue resolved) {
    if (!environment.shellOptionEnabled('nounset') ||
        resolved.isSet ||
        name == '@' ||
        name == '*' ||
        name == '#' ||
        name == '?') {
      return;
    }

    throw DashRuntimeException('$name: unbound variable');
  }

  DashExecutionResult _builtinAlias(List<String> arguments) {
    int index = 0;
    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (argument == '-p') {
        index += 1;
        continue;
      }
      if (argument.startsWith('-') && !argument.contains('=')) {
        return _builtinUsageError('alias', 'unsupported option: $argument');
      }
      break;
    }

    if (index >= arguments.length) {
      final List<MapEntry<String, String>> entries =
          environment.aliasesSnapshot().entries.toList(growable: false)..sort((
            MapEntry<String, String> left,
            MapEntry<String, String> right,
          ) {
            return left.key.compareTo(right.key);
          });
      final String output = entries
          .map(
            (MapEntry<String, String> entry) =>
                _formatAliasDefinition(entry.key, entry.value),
          )
          .join('\n');
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: output.isEmpty ? const <int>[] : utf8.encode('$output\n'),
        stderrBytes: const <int>[],
      );
    }

    final List<String> lines = <String>[];
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    int exitCode = 0;
    for (final String argument in arguments.sublist(index)) {
      final int separator = argument.indexOf('=');
      if (separator > 0) {
        final String name = argument.substring(0, separator);
        if (!_isValidAliasName(name)) {
          return _builtinUsageError('alias', 'not a valid alias name: $name');
        }
        environment.setAlias(name, argument.substring(separator + 1));
        continue;
      }

      final String? value = environment.aliasValue(argument);
      if (value == null) {
        exitCode = 1;
        stderrBuilder.add(utf8.encode('dash: alias: $argument: not found\n'));
        continue;
      }
      lines.add(_formatAliasDefinition(argument, value));
    }

    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: utf8.encode(output),
      stderrBytes: stderrBuilder.takeBytes(),
    );
  }

  DashExecutionResult _builtinUnalias(List<String> arguments) {
    bool clearAll = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (argument == '-a') {
        clearAll = true;
        index += 1;
        continue;
      }
      if (argument.startsWith('-')) {
        return _builtinUsageError('unalias', 'unsupported option: $argument');
      }
      break;
    }

    if (clearAll) {
      environment.clearAliases();
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    if (index >= arguments.length) {
      return _builtinUsageError('unalias', 'name argument required');
    }

    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    int exitCode = 0;
    for (final String name in arguments.sublist(index)) {
      if (environment.aliasValue(name) == null) {
        exitCode = 1;
        stderrBuilder.add(utf8.encode('dash: unalias: $name: not found\n'));
        continue;
      }
      environment.removeAlias(name);
    }

    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: const <int>[],
      stderrBytes: stderrBuilder.takeBytes(),
    );
  }

  String _formatAliasDefinition(String name, String value) =>
      'alias $name=${_shellQuote(value)}';

  bool _isValidAliasName(String name) =>
      name.isNotEmpty && !RegExp(r'[\s=]').hasMatch(name);

  DashExecutionResult _builtinCd(List<String> arguments) {
    if (arguments.length > 1) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: cd: too many arguments\n'),
      );
    }

    final String target = arguments.isEmpty
        ? (environment['HOME'] ?? environment.workingDirectory.path)
        : arguments.first;
    final String resolved = environment.resolvePath(target);
    final Directory directory = Directory(resolved);

    if (!directory.existsSync()) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          'dash: cd: no such file or directory: $target\n',
        ),
      );
    }

    final String nextPath = environment.shellOptionEnabled('physical')
        ? directory.resolveSymbolicLinksSync()
        : directory.absolute.path;
    environment.updateWorkingDirectory(nextPath);
    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _builtinCaller(List<String> arguments) {
    if (arguments.length > 1) {
      return _builtinUsageError('caller', 'too many arguments');
    }

    final int depth;
    if (arguments.isEmpty) {
      depth = 0;
    } else {
      depth = int.tryParse(arguments.first) ?? -1;
      if (depth < 0) {
        return _builtinUsageError('caller', 'numeric argument required');
      }
    }

    if (depth >= _callStack.length) {
      return const DashExecutionResult(
        exitCode: 1,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    final String functionName = _callStack[_callStack.length - 1 - depth];
    final String source = environment.argv0 ?? 'dash';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode('0 $functionName $source\n'),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _builtinDirs(List<String> arguments) {
    bool printPerLine = false;
    bool printWithIndex = false;

    for (final String argument in arguments) {
      switch (argument) {
        case '-c':
          environment.clearDirectoryStack();
          return const DashExecutionResult(
            exitCode: 0,
            stdoutBytes: <int>[],
            stderrBytes: <int>[],
          );
        case '-l':
          continue;
        case '-p':
          printPerLine = true;
        case '-v':
          printWithIndex = true;
        default:
          return _builtinUsageError('dirs', 'unsupported option: $argument');
      }
    }

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(
        _formatDirectoryStack(perLine: printPerLine, withIndex: printWithIndex),
      ),
      stderrBytes: const <int>[],
    );
  }

  Future<DashExecutionResult> _builtinDisown(List<String> arguments) async {
    bool allJobs = false;
    bool runningOnly = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }
      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'a':
            allJobs = true;
          case 'r':
            runningOnly = true;
          default:
            return _builtinUsageError('disown', 'unsupported option: -$option');
        }
      }
      index += 1;
    }

    final _ResolvedJobSelection selection = _resolveJobArguments(
      arguments.sublist(index),
      defaultToAll: allJobs,
      defaultToCurrent: !allJobs,
    );
    if (selection.error != null) {
      return _builtinUsageError('disown', selection.error!);
    }

    List<_BackgroundJob> jobs = selection.jobs;
    if (!allJobs && arguments.sublist(index).isEmpty && jobs.isEmpty) {
      return _builtinUsageError('disown', 'current: no such job');
    }

    if (runningOnly) {
      final List<_BackgroundJob> runningJobs = <_BackgroundJob>[];
      for (final _BackgroundJob job in jobs) {
        if (await job.refreshStatus() == _BackgroundJobStatus.running) {
          runningJobs.add(job);
        }
      }
      jobs = runningJobs;
    }

    for (final _BackgroundJob job in jobs) {
      job.markDisowned();
      _jobs.remove(job.id);
      _dropPendingJobNotifications(job);
      if (job.isDone) {
        await job.dispose();
      }
    }

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  void _dropPendingJobNotifications(_BackgroundJob job) {
    final List<_PendingJobNotification> retained = _pendingJobNotifications
        .where(
          (_PendingJobNotification notification) =>
              !identical(notification.job, job),
        )
        .toList(growable: false);
    _pendingJobNotifications
      ..clear()
      ..addAll(retained);
  }

  DashExecutionResult _builtinPushd(List<String> arguments) {
    if (arguments.length > 1) {
      return _builtinUsageError('pushd', 'too many arguments');
    }

    final String previousDirectory = environment.workingDirectory.path;
    if (arguments.isEmpty) {
      final String? nextDirectory = environment.rotateDirectoryStack();
      if (nextDirectory == null) {
        return _builtinUsageError('pushd', 'directory stack empty');
      }
      environment.updateWorkingDirectory(nextDirectory);
    } else {
      final DashExecutionResult changeResult = _builtinCd(arguments);
      if (changeResult.exitCode != 0) {
        return changeResult;
      }
      environment.pushDirectoryStackEntry(previousDirectory);
    }

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(_formatDirectoryStack()),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _builtinPopd(List<String> arguments) {
    if (arguments.isNotEmpty) {
      return _builtinUsageError('popd', 'too many arguments');
    }

    final String? nextDirectory = environment.popDirectoryStackEntry();
    if (nextDirectory == null) {
      return _builtinUsageError('popd', 'directory stack empty');
    }
    environment.updateWorkingDirectory(nextDirectory);
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(_formatDirectoryStack()),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _builtinTimes(List<String> arguments) {
    if (arguments.isNotEmpty) {
      return _builtinUsageError('times', 'too many arguments');
    }

    final String output =
        '${_formatTimesDuration(_sessionState.shellUserTime)} '
        '${_formatTimesDuration(_sessionState.shellSystemTime)}\n'
        '${_formatTimesDuration(_sessionState.childUserTime)} '
        '${_formatTimesDuration(_sessionState.childSystemTime)}\n';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _builtinHelp(List<String> arguments) {
    int index = 0;
    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (argument == '-s') {
        index += 1;
        continue;
      }
      if (argument.startsWith('-')) {
        return _builtinUsageError('help', 'unsupported option: $argument');
      }
      break;
    }

    final List<String> names = arguments.sublist(index).isEmpty
        ? (_builtinHelpSummaries.keys.toList()..sort())
        : arguments.sublist(index);
    final List<String> lines = <String>[];
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    int exitCode = 0;

    for (final String name in names) {
      final String? summary = _builtinHelpSummaries[name];
      if (summary == null) {
        exitCode = 1;
        stderrBuilder.add(
          utf8.encode("dash: help: no help topics match '$name'\n"),
        );
        continue;
      }
      lines.add('$name: $summary');
    }

    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: utf8.encode(output),
      stderrBytes: stderrBuilder.takeBytes(),
    );
  }

  DashExecutionResult _builtinGetopts(List<String> arguments) {
    if (arguments.length < 2) {
      return _builtinUsageError('getopts', 'optstring and name required');
    }

    String optstring = arguments.first;
    final bool silent = optstring.startsWith(':');
    if (silent) {
      optstring = optstring.substring(1);
    }

    final String variableName = arguments[1];
    if (!_isShellVariableName(variableName)) {
      return _builtinUsageError(
        'getopts',
        'not a valid identifier: $variableName',
      );
    }

    final bool explicitArguments = arguments.length > 2;
    final List<String> optionArguments = explicitArguments
        ? arguments.sublist(2)
        : environment.positionalParametersSnapshot();
    int optind = int.tryParse(environment['OPTIND'] ?? '1') ?? 1;
    if (optind < 1) {
      optind = 1;
    }

    if (_getoptsTrackedArguments == null ||
        !_sameStringLists(_getoptsTrackedArguments!, optionArguments) ||
        _getoptsTrackedExplicitArguments != explicitArguments) {
      _getoptsCharacterIndex = 1;
    }

    while (true) {
      if (optind > optionArguments.length) {
        environment.setVariable(variableName, '?');
        environment.unsetVariable('OPTARG');
        environment.setVariable('OPTIND', '$optind');
        _rememberGetoptsState(optionArguments, explicitArguments);
        return const DashExecutionResult(
          exitCode: 1,
          stdoutBytes: <int>[],
          stderrBytes: <int>[],
        );
      }

      final String currentArgument = optionArguments[optind - 1];
      if (_getoptsCharacterIndex <= 0 ||
          _getoptsCharacterIndex >= currentArgument.length) {
        _getoptsCharacterIndex = 1;
      }

      if (_getoptsCharacterIndex == 1) {
        if (currentArgument == '--') {
          environment.setVariable(variableName, '?');
          environment.unsetVariable('OPTARG');
          environment.setVariable('OPTIND', '${optind + 1}');
          _getoptsCharacterIndex = 1;
          _rememberGetoptsState(optionArguments, explicitArguments);
          return const DashExecutionResult(
            exitCode: 1,
            stdoutBytes: <int>[],
            stderrBytes: <int>[],
          );
        }
        if (!currentArgument.startsWith('-') || currentArgument == '-') {
          environment.setVariable(variableName, '?');
          environment.unsetVariable('OPTARG');
          environment.setVariable('OPTIND', '$optind');
          _getoptsCharacterIndex = 1;
          _rememberGetoptsState(optionArguments, explicitArguments);
          return const DashExecutionResult(
            exitCode: 1,
            stdoutBytes: <int>[],
            stderrBytes: <int>[],
          );
        }
      }

      final String option = currentArgument[_getoptsCharacterIndex];
      final int optionIndex = optstring.indexOf(option);
      final bool requiresArgument =
          optionIndex != -1 &&
          optionIndex + 1 < optstring.length &&
          optstring[optionIndex + 1] == ':';

      if (optionIndex == -1 || option == ':') {
        environment.setVariable(variableName, '?');
        if (silent) {
          environment.setVariable('OPTARG', option);
        } else {
          environment.unsetVariable('OPTARG');
        }
        optind += 1;
        _getoptsCharacterIndex = 1;
        environment.setVariable('OPTIND', '$optind');
        _rememberGetoptsState(optionArguments, explicitArguments);
        final List<int> stderrBytes = !silent && _shouldPrintGetoptsErrors()
            ? utf8.encode('dash: getopts: illegal option -- $option\n')
            : const <int>[];
        return DashExecutionResult(
          exitCode: 0,
          stdoutBytes: const <int>[],
          stderrBytes: stderrBytes,
        );
      }

      if (!requiresArgument) {
        environment.setVariable(variableName, option);
        environment.unsetVariable('OPTARG');
        if (_getoptsCharacterIndex + 1 < currentArgument.length) {
          _getoptsCharacterIndex += 1;
          environment.setVariable('OPTIND', '$optind');
        } else {
          optind += 1;
          _getoptsCharacterIndex = 1;
          environment.setVariable('OPTIND', '$optind');
        }
        _rememberGetoptsState(optionArguments, explicitArguments);
        return const DashExecutionResult(
          exitCode: 0,
          stdoutBytes: <int>[],
          stderrBytes: <int>[],
        );
      }

      String? optionArgument;
      if (_getoptsCharacterIndex + 1 < currentArgument.length) {
        optionArgument = currentArgument.substring(_getoptsCharacterIndex + 1);
        optind += 1;
      } else if (optind < optionArguments.length) {
        optionArgument = optionArguments[optind];
        optind += 2;
      }

      if (optionArgument == null) {
        optind += 1;
        _getoptsCharacterIndex = 1;
        environment.setVariable('OPTIND', '$optind');
        _rememberGetoptsState(optionArguments, explicitArguments);
        final List<int> stderrBytes = !silent && _shouldPrintGetoptsErrors()
            ? utf8.encode(
                'dash: getopts: option requires an argument -- $option\n',
              )
            : const <int>[];
        environment.setVariable(variableName, silent ? ':' : '?');
        if (silent) {
          environment.setVariable('OPTARG', option);
        } else {
          environment.unsetVariable('OPTARG');
        }
        return DashExecutionResult(
          exitCode: 0,
          stdoutBytes: const <int>[],
          stderrBytes: stderrBytes,
        );
      }

      _getoptsCharacterIndex = 1;
      environment.setVariable(variableName, option);
      environment.setVariable('OPTARG', optionArgument);
      environment.setVariable('OPTIND', '$optind');
      _rememberGetoptsState(optionArguments, explicitArguments);
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }
  }

  void _rememberGetoptsState(List<String> arguments, bool explicitArguments) {
    _getoptsTrackedArguments = List<String>.from(arguments);
    _getoptsTrackedExplicitArguments = explicitArguments;
  }

  bool _sameStringLists(List<String> left, List<String> right) {
    if (left.length != right.length) {
      return false;
    }
    for (int index = 0; index < left.length; index += 1) {
      if (left[index] != right[index]) {
        return false;
      }
    }
    return true;
  }

  bool _shouldPrintGetoptsErrors() => environment['OPTERR'] != '0';

  DashExecutionResult _builtinHash(List<String> arguments) {
    bool printTarget = false;
    bool clearCache = false;
    bool removeEntries = false;
    String? forcedPath;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'd':
            removeEntries = true;
          case 'p':
            if (index + 1 >= arguments.length) {
              return _builtinUsageError(
                'hash',
                'option requires an argument: -p',
              );
            }
            forcedPath = arguments[index + 1];
            index += 1;
          case 'r':
            clearCache = true;
          case 't':
            printTarget = true;
          default:
            return _builtinUsageError('hash', 'unsupported option: -$option');
        }
      }
      index += 1;
    }

    if (forcedPath != null) {
      if (index >= arguments.length) {
        return _builtinUsageError('hash', 'name argument required with -p');
      }
      if (arguments.length - index != 1) {
        return _builtinUsageError('hash', 'only one name can be used with -p');
      }

      final String name = arguments[index];
      final String path = environment.resolvePath(forcedPath);
      environment.setCommandHash(name, path);
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: printTarget ? utf8.encode('$path\n') : const <int>[],
        stderrBytes: const <int>[],
      );
    }

    if (clearCache) {
      environment.clearCommandHashes();
      if (index >= arguments.length) {
        return const DashExecutionResult(
          exitCode: 0,
          stdoutBytes: <int>[],
          stderrBytes: <int>[],
        );
      }
    }

    if (removeEntries) {
      for (final String name in arguments.sublist(index)) {
        environment.removeCommandHash(name);
      }
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    if (index >= arguments.length) {
      final List<MapEntry<String, String>> entries =
          environment.commandHashesSnapshot().entries.toList()
            ..sort((left, right) => left.key.compareTo(right.key));
      final String output = entries
          .map((MapEntry<String, String> entry) => entry.value)
          .join('\n');
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: output.isEmpty ? const <int>[] : utf8.encode('$output\n'),
        stderrBytes: const <int>[],
      );
    }

    final List<String> lines = <String>[];
    int exitCode = 0;
    for (final String name in arguments.sublist(index)) {
      final String? path = _resolveCommandPath(name);
      if (path == null) {
        exitCode = 1;
        continue;
      }
      environment.setCommandHash(name, path);
      if (printTarget) {
        lines.add(path);
      }
    }

    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _builtinUmask(List<String> arguments) {
    bool symbolic = false;
    bool printRestorable = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (argument == '-S') {
        symbolic = true;
        index += 1;
        continue;
      }
      if (argument == '-p') {
        printRestorable = true;
        index += 1;
        continue;
      }
      if (argument.startsWith('-')) {
        return _builtinUsageError('umask', 'unsupported option: $argument');
      }
      break;
    }

    if (arguments.length - index > 1) {
      return _builtinUsageError('umask', 'too many arguments');
    }

    if (index < arguments.length) {
      final int? parsed = _parseUmaskValue(arguments[index]);
      if (parsed == null) {
        return _builtinUsageError('umask', 'invalid mask: ${arguments[index]}');
      }
      environment.setUmaskValue(parsed);
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    final int mask = environment.umaskValue;
    final String output = printRestorable
        ? 'umask ${_formatUmaskNumeric(mask)}\n'
        : symbolic
        ? '${_formatUmaskSymbolic(mask)}\n'
        : '${_formatUmaskNumeric(mask)}\n';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  int? _parseUmaskValue(String value) {
    if (RegExp(r'^[0-7]{1,4}$').hasMatch(value)) {
      return int.parse(value, radix: 8) & 0x1FF;
    }

    int permissions = 0x1FF & ~environment.umaskValue;
    for (final String clause in value.split(',')) {
      final RegExpMatch? match = RegExp(
        r'^([ugoa]*)([=+-])([rwx]*)$',
      ).firstMatch(clause);
      if (match == null) {
        return null;
      }
      final String classes = match.group(1)!.isEmpty ? 'a' : match.group(1)!;
      final String operation = match.group(2)!;
      final String modes = match.group(3)!;
      int modeBits = 0;
      for (final String mode in modes.split('')) {
        switch (mode) {
          case 'r':
            modeBits |= 0x124;
          case 'w':
            modeBits |= 0x92;
          case 'x':
            modeBits |= 0x49;
          default:
            return null;
        }
      }

      final int classMask = _umaskClassMask(classes);
      switch (operation) {
        case '=':
          permissions = (permissions & ~classMask) | (modeBits & classMask);
        case '+':
          permissions |= modeBits & classMask;
        case '-':
          permissions &= ~(modeBits & classMask);
      }
    }

    return (~permissions) & 0x1FF;
  }

  int _umaskClassMask(String classes) {
    int mask = 0;
    for (final String char in classes.split('')) {
      switch (char) {
        case 'u':
          mask |= 0x1C0;
        case 'g':
          mask |= 0x38;
        case 'o':
          mask |= 0x7;
        case 'a':
          mask |= 0x1FF;
      }
    }
    return mask;
  }

  String _formatUmaskNumeric(int mask) => mask.toRadixString(8).padLeft(4, '0');

  String _formatUmaskSymbolic(int mask) {
    final int permissions = 0x1FF & ~mask;
    String groupString(int readBit, int writeBit, int executeBit) {
      final StringBuffer buffer = StringBuffer();
      if ((permissions & readBit) != 0) {
        buffer.write('r');
      }
      if ((permissions & writeBit) != 0) {
        buffer.write('w');
      }
      if ((permissions & executeBit) != 0) {
        buffer.write('x');
      }
      return buffer.toString();
    }

    return 'u=${groupString(0x100, 0x80, 0x40)},'
        'g=${groupString(0x20, 0x10, 0x8)},'
        'o=${groupString(0x4, 0x2, 0x1)}';
  }

  DashExecutionResult _builtinUlimit(List<String> arguments) {
    bool useSoft = false;
    bool useHard = false;
    bool printAll = false;
    String resource = 'f';
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'S':
            useSoft = true;
          case 'H':
            useHard = true;
          case 'a':
            printAll = true;
          case 'f':
          case 'n':
          case 't':
          case 'u':
            resource = option;
          default:
            return _builtinUsageError('ulimit', 'unsupported option: -$option');
        }
      }
      index += 1;
    }

    if (!useSoft && !useHard) {
      useSoft = true;
      useHard = true;
    }

    if (printAll) {
      final List<String> resources = <String>['f', 'n', 't', 'u'];
      final String output = resources
          .map((String name) {
            return '${_ulimitResourceName(name).padRight(24)} ${_formatUlimitValue(environment.ulimit(name, hard: useHard && !useSoft) ?? environment.ulimit(name))}';
          })
          .join('\n');
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: utf8.encode('$output\n'),
        stderrBytes: const <int>[],
      );
    }

    if (arguments.length - index > 1) {
      return _builtinUsageError('ulimit', 'too many arguments');
    }

    if (index >= arguments.length) {
      final int? value = environment.ulimit(
        resource,
        hard: useHard && !useSoft,
      );
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: utf8.encode('${_formatUlimitValue(value)}\n'),
        stderrBytes: const <int>[],
      );
    }

    final int? parsed = _parseUlimitValue(arguments[index], resource: resource);
    if (parsed == _ulimitParseInvalid) {
      return _builtinUsageError('ulimit', 'invalid limit: ${arguments[index]}');
    }

    environment.setUlimit(resource, parsed, hard: useHard, soft: useSoft);
    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  static const int _ulimitParseInvalid = -0x7fffffff;

  int? _parseUlimitValue(String value, {required String resource}) {
    switch (value) {
      case 'unlimited':
        return null;
      case 'soft':
        return environment.ulimit(resource, hard: false);
      case 'hard':
        return environment.ulimit(resource, hard: true);
    }

    final int? parsed = int.tryParse(value);
    if (parsed == null || parsed < 0) {
      return _ulimitParseInvalid;
    }
    return parsed;
  }

  String _formatUlimitValue(int? value) =>
      value == null ? 'unlimited' : '$value';

  String _ulimitResourceName(String option) => switch (option) {
    'f' => 'file size',
    'n' => 'open files',
    't' => 'cpu time',
    'u' => 'user processes',
    _ => option,
  };

  DashExecutionResult _builtinSuspend(List<String> arguments) {
    bool force = false;
    for (final String argument in arguments) {
      if (argument == '-f') {
        force = true;
        continue;
      }
      return _builtinUsageError('suspend', 'unsupported option: $argument');
    }

    if (!environment.shellOptionEnabled('monitor') && !force) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          'dash: suspend: cannot suspend: no job control\n',
        ),
      );
    }

    return DashExecutionResult(
      exitCode: 1,
      stdoutBytes: const <int>[],
      stderrBytes: utf8.encode(
        'dash: suspend: interpreter-managed shell cannot suspend itself\n',
      ),
    );
  }

  Future<DashExecutionResult> _builtinKill(List<String> arguments) async {
    if (arguments.isEmpty) {
      return _builtinUsageError('kill', 'pid or jobspec required');
    }

    ProcessSignal signal = ProcessSignal.sigterm;
    bool listSignals = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (argument == '-l' || argument == '-L') {
        listSignals = true;
        index += 1;
        continue;
      }
      if (argument == '-s') {
        if (index + 1 >= arguments.length) {
          return _builtinUsageError('kill', 'signal name required');
        }
        final ProcessSignal? resolved = _resolveKillSignal(
          arguments[index + 1],
        );
        if (resolved == null) {
          return _builtinUsageError(
            'kill',
            'invalid signal specification: ${arguments[index + 1]}',
          );
        }
        signal = resolved;
        index += 2;
        continue;
      }
      if (argument.startsWith('-') && argument != '-') {
        final ProcessSignal? resolved = _resolveKillSignal(
          argument.substring(1),
        );
        if (resolved == null) {
          return _builtinUsageError(
            'kill',
            'invalid signal specification: $argument',
          );
        }
        signal = resolved;
        index += 1;
        continue;
      }
      break;
    }

    if (listSignals) {
      if (index >= arguments.length) {
        final List<MapEntry<String, ProcessSignal>> entries =
            _signalNameMap.entries.toList(growable: false)..sort(
              (
                MapEntry<String, ProcessSignal> left,
                MapEntry<String, ProcessSignal> right,
              ) => left.value.signalNumber.compareTo(right.value.signalNumber),
            );
        final String output = entries
            .map((MapEntry<String, ProcessSignal> entry) => entry.key)
            .join(' ');
        return DashExecutionResult(
          exitCode: 0,
          stdoutBytes: utf8.encode('$output\n'),
          stderrBytes: const <int>[],
        );
      }

      final List<String> lines = <String>[];
      for (final String specifier in arguments.sublist(index)) {
        final String? description = _describeKillSignalSpecifier(specifier);
        if (description == null) {
          return _builtinUsageError(
            'kill',
            'invalid signal specification: $specifier',
          );
        }
        lines.add(description);
      }
      final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: utf8.encode(output),
        stderrBytes: const <int>[],
      );
    }

    if (index >= arguments.length) {
      return _builtinUsageError('kill', 'pid or jobspec required');
    }

    bool delivered = false;
    for (final String target in arguments.sublist(index)) {
      if (target.startsWith('%')) {
        final _BackgroundJob? job = _jobForSpecifier(target);
        if (job == null) {
          return _builtinUsageError('kill', 'no such job: $target');
        }
        delivered = await job.sendSignal(signal) || delivered;
        continue;
      }

      final int? pid = int.tryParse(target);
      if (pid == null) {
        return _builtinUsageError('kill', 'invalid pid: $target');
      }
      delivered = Process.killPid(pid, signal) || delivered;
    }

    return DashExecutionResult(
      exitCode: delivered ? 0 : 1,
      stdoutBytes: const <int>[],
      stderrBytes: const <int>[],
    );
  }

  String _formatDirectoryStack({bool perLine = false, bool withIndex = false}) {
    final List<String> entries = <String>[
      environment.workingDirectory.path,
      ...environment.directoryStackSnapshot(),
    ];
    if (perLine || withIndex) {
      final List<String> lines = <String>[];
      for (int index = 0; index < entries.length; index += 1) {
        lines.add(withIndex ? '$index  ${entries[index]}' : entries[index]);
      }
      return lines.isEmpty ? '' : '${lines.join('\n')}\n';
    }
    return entries.isEmpty ? '' : '${entries.join(' ')}\n';
  }

  ProcessSignal? _resolveKillSignal(String value) {
    final String normalized = value.toUpperCase().startsWith('SIG')
        ? value.toUpperCase().substring(3)
        : value.toUpperCase();
    final int? signalNumber = int.tryParse(normalized);
    if (signalNumber != null) {
      return _signalNumberMap[signalNumber];
    }
    return _signalNameMap[normalized];
  }

  String? _describeKillSignalSpecifier(String value) {
    final int? parsedNumber = int.tryParse(value);
    if (parsedNumber != null) {
      final int normalizedNumber = parsedNumber > 128
          ? parsedNumber - 128
          : parsedNumber;
      final ProcessSignal? signal = _signalNumberMap[normalizedNumber];
      return signal == null ? null : _signalNameForKillSignal(signal);
    }

    final ProcessSignal? signal = _resolveKillSignal(value);
    return signal == null ? null : '${signal.signalNumber}';
  }

  String? _signalNameForKillSignal(ProcessSignal signal) {
    for (final MapEntry<String, ProcessSignal> entry
        in _signalNameMap.entries) {
      if (entry.value == signal) {
        return entry.key;
      }
    }
    return null;
  }

  Future<String?> _normalizeBuiltinAssignmentTarget(
    String value, {
    required bool associative,
  }) async {
    final _VariableReference? reference = _parseVariableReference(value);
    if (reference == null) {
      return _isShellVariableName(value) ? value : null;
    }

    if (reference.subscript == null) {
      return reference.name;
    }

    final String subscript = reference.subscript!;
    if (subscript.isEmpty || subscript == '@' || subscript == '*') {
      return null;
    }

    if (associative) {
      return '${reference.name}[$subscript]';
    }

    final String normalizedSubscript = await _normalizeArraySubscriptLiteral(
      reference.name,
      subscript,
      associative: false,
    );
    if (int.tryParse(normalizedSubscript) == null ||
        int.parse(normalizedSubscript) < 0) {
      return null;
    }
    return '${reference.name}[$normalizedSubscript]';
  }

  Map<String, String> _currentArrayValuesForBuiltinAssignment(
    String name, {
    required bool associative,
  }) {
    if (environment.hasIndexedArray(name)) {
      return <String, String>{...environment.indexedArraysSnapshot()[name]!};
    }

    if (!associative && environment.containsVariable(name)) {
      return <String, String>{'0': environment[name] ?? ''};
    }

    return <String, String>{};
  }

  void _assignArrayElementForDeclaration(
    String name,
    String subscript,
    String value, {
    required bool associative,
  }) {
    final Map<String, String> values = _currentArrayValuesForBuiltinAssignment(
      name,
      associative: associative,
    );
    values[subscript] = value;
    environment.assignArray(name, values, associative: associative);
  }

  void _assignLocalArrayElementForDeclaration(
    String name,
    String subscript,
    String value, {
    required bool associative,
  }) {
    final Map<String, String> values = _currentArrayValuesForBuiltinAssignment(
      name,
      associative: associative,
    );
    values[subscript] = value;
    environment.declareLocalArray(
      name,
      values: values,
      associative: associative,
      assignValue: true,
    );
  }

  Future<DashExecutionResult> _builtinDeclare(
    List<_PreparedArgumentItem> arguments,
  ) async {
    bool declareIndexedArray = false;
    bool declareAssociativeArray = false;
    bool declareNameref = false;
    bool printValues = false;
    int index = 0;

    while (index < arguments.length) {
      if (arguments[index] case _PreparedWordArgument(
        value: final String argument,
      )) {
        if (argument == '--') {
          index += 1;
          break;
        }
        if (!argument.startsWith('-') || argument == '-') {
          break;
        }

        for (final String option in argument.substring(1).split('')) {
          switch (option) {
            case 'a':
              declareIndexedArray = true;
            case 'A':
              declareAssociativeArray = true;
            case 'n':
              declareNameref = true;
            case 'p':
              printValues = true;
            default:
              return _builtinUsageError(
                'declare',
                'unsupported option: -$option',
              );
          }
        }

        index += 1;
        continue;
      } else {
        break;
      }
    }

    if ((declareIndexedArray && declareAssociativeArray) ||
        (declareIndexedArray && declareNameref) ||
        (declareAssociativeArray && declareNameref)) {
      return _builtinUsageError(
        'declare',
        'cannot combine array and nameref declarations',
      );
    }

    if (printValues) {
      final List<String> lines = <String>[];
      for (final _PreparedArgumentItem item in arguments.sublist(index)) {
        if (item case _PreparedWordArgument(value: final String name)) {
          if (environment.isNameref(name)) {
            lines.add('declare -n $name=${environment.namerefTarget(name)}');
            continue;
          }
          if (environment.hasIndexedArray(name)) {
            final List<String> keys = environment.indexedArrayKeys(name);
            final String flag = environment.isAssociativeArray(name)
                ? '-A'
                : '-a';
            if (keys.isEmpty) {
              lines.add('declare $flag $name');
              continue;
            }

            final Map<String, String> array = environment
                .indexedArraysSnapshot()[name]!;
            final String initializer = keys
                .map((String key) => '[$key]=${_shellQuote(array[key] ?? '')}')
                .join(' ');
            lines.add('declare $flag $name=($initializer)');
            continue;
          }
          if (environment.containsVariable(name)) {
            lines.add(
              'declare -- $name=${_shellQuote(environment[name] ?? '')}',
            );
          }
        }
      }

      final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: utf8.encode(output),
        stderrBytes: const <int>[],
      );
    }

    for (final _PreparedArgumentItem item in arguments.sublist(index)) {
      if (item case _PreparedArrayLiteralArgument(
        name: final String name,
        values: final Map<String, String> values,
        entries: final List<_ExpandedArrayLiteralEntry> entries,
        associative: final bool associative,
        append: final bool append,
      )) {
        if (declareNameref) {
          return _builtinUsageError(
            'declare',
            'nameref declarations require name=target',
          );
        }
        if (declareIndexedArray && associative) {
          return _builtinUsageError(
            'declare',
            'associative array literals require -A',
          );
        }

        _applyArrayLiteralAssignment(
          name,
          _ExpandedArrayLiteral(
            values: values,
            entries: entries,
            associative: associative,
            processSubstitutions: const <_PreparedProcessSubstitution>[],
            stderrBytes: const <int>[],
            lastCommandSubstitutionExitCode: null,
          ),
          append: append,
          associativeOverride: declareAssociativeArray,
        );
        continue;
      }

      final String argument = (item as _PreparedWordArgument).value;
      final _BuiltinAssignmentArgument? assignment =
          _parseBuiltinAssignmentArgument(argument, allowArrayReference: true);

      if (declareNameref) {
        if (assignment == null ||
            !_isVariableReferenceExpression(assignment.value)) {
          return _builtinUsageError(
            'declare',
            'nameref declarations require name=target',
          );
        }
        environment.defineNameref(assignment.name, assignment.value);
        continue;
      }

      final String name = assignment?.name ?? argument;
      final _VariableReference? targetReference = assignment == null
          ? null
          : _parseVariableReference(assignment.name);
      final String targetName = targetReference?.name ?? name;
      final bool associativeTarget =
          declareAssociativeArray ||
          (!declareIndexedArray && environment.isAssociativeArray(targetName));
      final String? normalizedName = assignment == null
          ? (_isShellVariableName(name) ? name : null)
          : await _normalizeBuiltinAssignmentTarget(
              assignment.name,
              associative: associativeTarget,
            );
      if (normalizedName == null) {
        return _builtinUsageError('declare', 'not a valid identifier: $name');
      }

      if (declareIndexedArray || declareAssociativeArray) {
        if (assignment != null) {
          final _VariableReference? reference = _parseVariableReference(
            normalizedName,
          );
          if (reference?.subscript == null) {
            return _builtinUsageError(
              'declare',
              'array declarations do not support scalar assignment syntax',
            );
          }
          _assignArrayElementForDeclaration(
            reference!.name,
            reference.subscript!,
            assignment.value,
            associative: declareAssociativeArray,
          );
          continue;
        }

        if (declareAssociativeArray) {
          environment.declareAssociativeArray(normalizedName);
        } else {
          environment.declareIndexedArray(normalizedName);
        }
        continue;
      }

      if (assignment != null) {
        final _VariableReference? reference = _parseVariableReference(
          normalizedName,
        );
        if (reference?.subscript != null) {
          _assignArrayElementForDeclaration(
            reference!.name,
            reference.subscript!,
            assignment.value,
            associative: associativeTarget,
          );
        } else {
          environment.setVariable(normalizedName, assignment.value);
        }
        continue;
      }

      if (!environment.containsVariable(normalizedName)) {
        environment.setVariable(normalizedName, '');
      }
    }

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _builtinEcho(List<String> arguments) {
    bool trailingNewline = true;
    int index = 0;
    while (index < arguments.length && arguments[index] == '-n') {
      trailingNewline = false;
      index += 1;
    }

    final String text = arguments.skip(index).join(' ');
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(trailingNewline ? '$text\n' : text),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _builtinEnv(Map<String, String> temporaryVariables) {
    final Map<String, String> variables = environment.buildProcessEnvironment(
      overlay: temporaryVariables,
    );
    final List<String> entries =
        variables.entries
            .map(
              (MapEntry<String, String> entry) => '${entry.key}=${entry.value}',
            )
            .toList()
          ..sort();

    final String output = entries.isEmpty ? '' : '${entries.join('\n')}\n';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  Future<DashExecutionResult> _builtinBuiltin(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
    required Map<String, String> temporaryVariables,
  }) async {
    if (arguments.isEmpty) {
      return _builtinUsageError('builtin', 'command name required');
    }

    final String name = arguments.first;
    final List<String> builtinArguments = arguments.sublist(1);
    if (!_isBuiltinName(name)) {
      return _builtinUsageError('builtin', '$name: not a shell builtin');
    }

    if (name == 'exec') {
      return _executeExecBuiltin(
        builtinArguments,
        stdinDescriptor: stdinDescriptor,
        descriptors: descriptors,
        temporaryVariables: temporaryVariables,
      );
    }

    final DashExecutionResult? result = await _runBuiltin(
      name,
      builtinArguments,
      argumentItems: builtinArguments
          .map(_PreparedWordArgument.new)
          .toList(growable: false),
      stdinDescriptor: stdinDescriptor,
      descriptors: descriptors,
      temporaryVariables: temporaryVariables,
    );
    return result ??
        _builtinUsageError('builtin', '$name: not a shell builtin');
  }

  Future<DashExecutionResult> _builtinCommand(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
    required Map<String, String> temporaryVariables,
  }) async {
    bool verbose = false;
    bool terse = false;
    bool useDefaultPath = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'v':
            terse = true;
          case 'V':
            verbose = true;
          case 'p':
            useDefaultPath = true;
          default:
            return _builtinUsageError(
              'command',
              'unsupported option: -$option',
            );
        }
      }
      index += 1;
    }

    if (terse || verbose) {
      final List<String> lines = <String>[];
      int exitCode = 0;
      for (final String name in arguments.sublist(index)) {
        final _CommandLookupResult? result = _lookupCommand(
          name,
          includeFunctions: true,
          useDefaultPath: useDefaultPath,
        );
        if (result == null) {
          exitCode = 1;
          continue;
        }
        lines.add(
          verbose
              ? _commandVerboseDescription(name, result)
              : _commandTerseDescription(name, result),
        );
      }
      final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
      return DashExecutionResult(
        exitCode: exitCode,
        stdoutBytes: utf8.encode(output),
        stderrBytes: const <int>[],
      );
    }

    if (index >= arguments.length) {
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    final String name = arguments[index];
    final List<String> commandArguments = arguments.sublist(index + 1);
    final Map<String, String> commandEnvironment = useDefaultPath
        ? <String, String>{...temporaryVariables, 'PATH': _defaultSearchPath()}
        : temporaryVariables;

    if (name == 'exec') {
      return _executeExecBuiltin(
        commandArguments,
        stdinDescriptor: stdinDescriptor,
        descriptors: descriptors,
        temporaryVariables: commandEnvironment,
      );
    }

    if (_isBuiltinName(name)) {
      final DashExecutionResult? result = await _runBuiltin(
        name,
        commandArguments,
        argumentItems: commandArguments
            .map(_PreparedWordArgument.new)
            .toList(growable: false),
        stdinDescriptor: stdinDescriptor,
        descriptors: descriptors,
        temporaryVariables: commandEnvironment,
      );
      if (result != null) {
        return result;
      }
    }

    if (_isInternalToolName(name)) {
      final DashExecutionResult? result = await _runInternalTool(
        name,
        commandArguments,
        stdinDescriptor: stdinDescriptor,
      );
      if (result != null) {
        return result;
      }
    }

    return _runExternalCommand(
      name,
      commandArguments,
      stdinDescriptor: stdinDescriptor,
      descriptors: descriptors,
      temporaryVariables: commandEnvironment,
    );
  }

  DashExecutionResult _builtinType(List<String> arguments) {
    bool allMatches = false;
    bool typeOnly = false;
    bool pathOnly = false;
    bool forcePath = false;
    bool skipFunctions = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'a':
            allMatches = true;
          case 't':
            typeOnly = true;
          case 'p':
            pathOnly = true;
          case 'P':
            pathOnly = true;
            forcePath = true;
          case 'f':
            skipFunctions = true;
          default:
            return _builtinUsageError('type', 'unsupported option: -$option');
        }
      }
      index += 1;
    }

    if (index >= arguments.length) {
      return _builtinUsageError('type', 'name argument required');
    }

    final List<String> lines = <String>[];
    int exitCode = 0;
    for (final String name in arguments.sublist(index)) {
      List<_CommandLookupResult> matches = _lookupCommands(
        name,
        includeFunctions: !skipFunctions,
        useDefaultPath: forcePath,
      );
      if (forcePath || pathOnly) {
        matches = matches
            .where((_CommandLookupResult result) {
              return result.kind == _CommandLookupKind.file;
            })
            .toList(growable: false);
      }
      if (matches.isEmpty) {
        exitCode = 1;
        continue;
      }
      if (!allMatches) {
        matches = <_CommandLookupResult>[matches.first];
      }

      for (final _CommandLookupResult match in matches) {
        if (typeOnly) {
          lines.add(_commandShortDescription(match));
        } else if (pathOnly) {
          if (match.path != null) {
            lines.add(match.path!);
          }
        } else {
          lines.add(_commandVerboseDescription(name, match));
        }
      }
    }

    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  Future<DashExecutionResult> _builtinEval(List<String> arguments) async {
    if (arguments.isEmpty) {
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    final Program program = _parseProgram(arguments.join(' '));
    return executeProgram(program, respectErrexit: false);
  }

  DashExecutionResult _builtinPrintf(List<String> arguments) {
    if (arguments.isEmpty) {
      return _builtinUsageError('printf', 'format argument required');
    }

    String? assignVariable;
    int index = 0;
    if (arguments.length >= 3 && arguments[0] == '-v') {
      assignVariable = arguments[1];
      if (!_isShellVariableName(assignVariable)) {
        return _builtinUsageError(
          'printf',
          'not a valid identifier: $assignVariable',
        );
      }
      index = 2;
    }

    if (index >= arguments.length) {
      return _builtinUsageError('printf', 'format argument required');
    }

    final String format = arguments[index];
    final List<String> values = arguments.sublist(index + 1);
    final String output = _formatPrintfOutput(format, values);
    if (assignVariable != null) {
      environment.setVariable(assignVariable, output);
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  Future<DashExecutionResult> _builtinLet(List<String> arguments) async {
    if (arguments.isEmpty) {
      return const DashExecutionResult(
        exitCode: 1,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    int lastValue = 0;
    try {
      for (final String expression in arguments) {
        final _ArithmeticEvaluationResult result = await _evaluateArithmetic(
          expression,
        );
        stderrBuilder.add(result.stderrBytes);
        lastValue = result.value;
      }
    } on _ArithmeticSyntaxException catch (error) {
      stderrBuilder.add(utf8.encode('dash: let: ${error.message}\n'));
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: stderrBuilder.takeBytes(),
      );
    }

    return DashExecutionResult(
      exitCode: lastValue == 0 ? 1 : 0,
      stdoutBytes: const <int>[],
      stderrBytes: stderrBuilder.takeBytes(),
    );
  }

  Future<DashExecutionResult> _builtinRead(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
  }) async {
    bool raw = false;
    String? prompt;
    String? arrayName;
    int? descriptor;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      if (argument == '-r') {
        raw = true;
      } else if (argument == '-p') {
        if (index + 1 >= arguments.length) {
          return _builtinUsageError('read', 'option requires an argument: -p');
        }
        prompt = arguments[index + 1];
        index += 1;
      } else if (argument == '-a') {
        if (index + 1 >= arguments.length) {
          return _builtinUsageError('read', 'option requires an argument: -a');
        }
        arrayName = arguments[index + 1];
        if (!_isShellVariableName(arrayName)) {
          return _builtinUsageError(
            'read',
            'not a valid identifier: $arrayName',
          );
        }
        index += 1;
      } else if (argument == '-u') {
        if (index + 1 >= arguments.length) {
          return _builtinUsageError('read', 'option requires an argument: -u');
        }
        descriptor = int.tryParse(arguments[index + 1]);
        if (descriptor == null) {
          return _builtinUsageError('read', 'numeric argument required for -u');
        }
        index += 1;
      } else {
        return _builtinUsageError('read', 'unsupported option: $argument');
      }

      index += 1;
    }

    final List<String> names = arguments.sublist(index);
    if (arrayName != null && names.isNotEmpty) {
      return _builtinUsageError(
        'read',
        'cannot combine -a with variable names',
      );
    }

    final _ReadInputResult inputResult = await _readBuiltinInput(
      stdinDescriptor: stdinDescriptor,
      descriptors: descriptors,
      descriptor: descriptor,
    );
    if (inputResult.stderrBytes != null) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: prompt == null ? const <int>[] : utf8.encode(prompt),
        stderrBytes: inputResult.stderrBytes!,
      );
    }

    if (inputResult.line == null) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: prompt == null ? const <int>[] : utf8.encode(prompt),
        stderrBytes: const <int>[],
      );
    }

    String line = inputResult.line!;
    if (!raw) {
      line = _decodeBackslashEscapes(line);
    }

    final List<String> fields = _readFieldsFromLine(line);
    if (arrayName != null) {
      final Map<String, String> values = <String, String>{
        for (int itemIndex = 0; itemIndex < fields.length; itemIndex += 1)
          '$itemIndex': fields[itemIndex],
      };
      environment.assignArray(arrayName, values, associative: false);
    } else {
      _assignReadVariables(names, fields);
    }

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: prompt == null ? const <int>[] : utf8.encode(prompt),
      stderrBytes: const <int>[],
    );
  }

  Future<DashExecutionResult> _builtinMapfile(
    List<String> arguments, {
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
  }) async {
    bool stripTerminator = false;
    int? descriptor;
    int? count;
    int origin = 0;
    int skip = 0;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      if (argument == '-t') {
        stripTerminator = true;
      } else if (argument == '-u') {
        if (index + 1 >= arguments.length) {
          return _builtinUsageError(
            'mapfile',
            'option requires an argument: -u',
          );
        }
        descriptor = int.tryParse(arguments[index + 1]);
        if (descriptor == null) {
          return _builtinUsageError(
            'mapfile',
            'numeric argument required for -u',
          );
        }
        index += 1;
      } else if (argument == '-n') {
        if (index + 1 >= arguments.length) {
          return _builtinUsageError(
            'mapfile',
            'option requires an argument: -n',
          );
        }
        count = int.tryParse(arguments[index + 1]);
        if (count == null || count < 0) {
          return _builtinUsageError(
            'mapfile',
            'numeric argument required for -n',
          );
        }
        index += 1;
      } else if (argument == '-O') {
        if (index + 1 >= arguments.length) {
          return _builtinUsageError(
            'mapfile',
            'option requires an argument: -O',
          );
        }
        origin = int.tryParse(arguments[index + 1]) ?? -1;
        if (origin < 0) {
          return _builtinUsageError(
            'mapfile',
            'numeric argument required for -O',
          );
        }
        index += 1;
      } else if (argument == '-s') {
        if (index + 1 >= arguments.length) {
          return _builtinUsageError(
            'mapfile',
            'option requires an argument: -s',
          );
        }
        skip = int.tryParse(arguments[index + 1]) ?? -1;
        if (skip < 0) {
          return _builtinUsageError(
            'mapfile',
            'numeric argument required for -s',
          );
        }
        index += 1;
      } else {
        return _builtinUsageError('mapfile', 'unsupported option: $argument');
      }

      index += 1;
    }

    if (arguments.length - index > 1) {
      return _builtinUsageError('mapfile', 'too many arguments');
    }

    final String arrayName = index < arguments.length
        ? arguments[index]
        : 'MAPFILE';
    if (!_isShellVariableName(arrayName)) {
      return _builtinUsageError(
        'mapfile',
        'not a valid identifier: $arrayName',
      );
    }

    final _ReadDescriptorResolution resolution = _resolveReadDescriptor(
      stdinDescriptor: stdinDescriptor,
      descriptors: descriptors,
      descriptor: descriptor,
    );
    if (resolution.stderrBytes != null) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: resolution.stderrBytes!,
      );
    }

    for (int skipped = 0; skipped < skip; skipped += 1) {
      final _DescriptorLineReadResult lineRead = await _readLineFromDescriptor(
        resolution.fileDescriptor,
        resolution.descriptor!,
      );
      if (lineRead case _DescriptorLineReadFailure(:final stderrBytes)) {
        return DashExecutionResult(
          exitCode: 1,
          stdoutBytes: const <int>[],
          stderrBytes: stderrBytes,
        );
      }
      if ((lineRead as _DescriptorLineReadSuccess).line == null) {
        break;
      }
    }

    final Map<String, String> values = origin == 0
        ? <String, String>{}
        : <String, String>{...?environment.indexedArraysSnapshot()[arrayName]};
    int nextIndex = origin;
    int readCount = 0;
    while (count == null || readCount < count) {
      final _DescriptorLineReadResult lineRead = await _readLineFromDescriptor(
        resolution.fileDescriptor,
        resolution.descriptor!,
      );
      if (lineRead case _DescriptorLineReadFailure(:final stderrBytes)) {
        return DashExecutionResult(
          exitCode: 1,
          stdoutBytes: const <int>[],
          stderrBytes: stderrBytes,
        );
      }
      final String? line = (lineRead as _DescriptorLineReadSuccess).line;
      if (line == null) {
        break;
      }

      values['$nextIndex'] = stripTerminator ? line : '$line\n';
      nextIndex += 1;
      readCount += 1;
    }

    environment.assignArray(arrayName, values, associative: false);
    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _builtinShopt(List<String> arguments) {
    bool setOption = false;
    bool unsetOption = false;
    bool queryOnly = false;
    bool printRestorable = false;
    bool useShellOptions = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }
      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'o':
            useShellOptions = true;
          case 'p':
            printRestorable = true;
          case 'q':
            queryOnly = true;
          case 's':
            setOption = true;
          case 'u':
            unsetOption = true;
          default:
            return _builtinUsageError('shopt', 'unsupported option: -$option');
        }
      }

      index += 1;
    }

    if (setOption && unsetOption) {
      return _builtinUsageError('shopt', 'cannot combine -s and -u');
    }

    final List<String> names = arguments.sublist(index);
    for (final String name in names) {
      final bool known = useShellOptions
          ? _shellOptionDefinitionByName(name) != null
          : _shoptOptionDefinitionByName(name) != null;
      if (!known) {
        return _builtinUsageError('shopt', 'invalid shell option name: $name');
      }
    }

    if (queryOnly) {
      int exitCode = 0;
      for (final String name in names) {
        final bool enabled = useShellOptions
            ? environment.shellOptionEnabled(name)
            : environment.shoptOptionEnabled(name);
        if (!enabled) {
          exitCode = 1;
        }
      }
      return DashExecutionResult(
        exitCode: exitCode,
        stdoutBytes: const <int>[],
        stderrBytes: const <int>[],
      );
    }

    if (setOption || unsetOption) {
      final bool enabled = setOption;
      for (final String name in names) {
        if (useShellOptions) {
          environment.setShellOption(name, enabled);
        } else {
          environment.setShoptOption(name, enabled);
        }
      }
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    return _printShoptOptions(
      restorable: printRestorable,
      useShellOptions: useShellOptions,
      names: names.isEmpty ? null : names,
    );
  }

  Future<DashExecutionResult> _builtinJobs(List<String> arguments) async {
    bool longFormat = false;
    bool pidOnly = false;
    bool runningOnly = false;
    bool stoppedOnly = false;
    bool parsingOptions = true;
    final List<String> selectionArguments = <String>[];

    for (final String argument in arguments) {
      if (!parsingOptions || argument == '--') {
        if (argument == '--') {
          parsingOptions = false;
        } else {
          selectionArguments.add(argument);
        }
        continue;
      }

      if (!argument.startsWith('-') || argument == '-') {
        selectionArguments.add(argument);
        continue;
      }

      if (argument == '-l') {
        longFormat = true;
        continue;
      }
      if (argument == '-p') {
        pidOnly = true;
        continue;
      }
      if (argument == '-r') {
        runningOnly = true;
        continue;
      }
      if (argument == '-s') {
        stoppedOnly = true;
        continue;
      }

      return _builtinUsageError('jobs', 'unsupported option: $argument');
    }

    if (runningOnly && stoppedOnly) {
      return _builtinUsageError('jobs', 'cannot combine -r and -s');
    }

    final _ResolvedJobSelection selection = _resolveJobArguments(
      selectionArguments,
      defaultToAll: true,
    );
    if (selection.error != null) {
      return _builtinUsageError('jobs', selection.error!);
    }

    final List<String> lines = <String>[];
    for (final _BackgroundJob job in selection.jobs) {
      final _BackgroundJobStatus status = await job.refreshStatus();
      if (runningOnly && status != _BackgroundJobStatus.running) {
        continue;
      }
      if (stoppedOnly && status != _BackgroundJobStatus.stopped) {
        continue;
      }

      if (pidOnly) {
        final int? pid = job.displayPid;
        if (pid != null) {
          lines.add('$pid');
        }
        continue;
      }
      lines.add(_formatJobLine(job, longFormat: longFormat));
    }

    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  void _handleBackgroundJobStatusChange(
    _BackgroundJob job,
    _BackgroundJobStatus previous,
    _BackgroundJobStatus current,
  ) {
    if (previous == current || current == _BackgroundJobStatus.running) {
      return;
    }

    _pendingJobNotifications.addLast(_PendingJobNotification(job, current));
  }

  String _formatJobNotification(_PendingJobNotification notification) {
    return _formatJobLine(
      notification.job,
      longFormat: false,
      status: notification.status,
    );
  }

  String _formatJobLine(
    _BackgroundJob job, {
    required bool longFormat,
    _BackgroundJobStatus? status,
  }) {
    final _BackgroundJob? current = _currentJob();
    final _BackgroundJob? previous = _previousJob(current);
    final String marker = identical(job, current)
        ? '+'
        : identical(job, previous)
        ? '-'
        : ' ';
    final String prefix = '[${job.id}]$marker';
    final String statusLabel = switch (status ?? job.lastKnownStatus) {
      _BackgroundJobStatus.running => 'Running',
      _BackgroundJobStatus.stopped => 'Stopped',
      _BackgroundJobStatus.done => 'Done',
    };
    if (longFormat) {
      final String pidText = job.pidSummary.isEmpty
          ? ' -'
          : ' ${job.pidSummary}';
      return '$prefix $statusLabel$pidText ${job.command}';
    }
    return '$prefix $statusLabel ${job.command}';
  }

  Future<DashExecutionResult> _builtinWait(List<String> arguments) async {
    final _ResolvedJobSelection selection = _resolveJobArguments(
      arguments,
      defaultToAll: true,
    );
    if (selection.error != null) {
      return _builtinUsageError('wait', selection.error!);
    }

    if (selection.jobs.isEmpty) {
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    final _OutputAccumulator output = _OutputAccumulator();
    int exitCode = 0;
    for (final _BackgroundJob job in selection.jobs) {
      final DashExecutionResult result = await job.wait();
      _jobs.remove(job.id);
      await job.dispose();
      output.addResult(result);
      exitCode = result.exitCode;
    }

    return output.build(exitCode: exitCode);
  }

  Future<DashExecutionResult> _builtinFg(List<String> arguments) async {
    final _ResolvedJobSelection selection = _resolveJobArguments(
      arguments,
      defaultToCurrent: true,
    );
    if (selection.error != null) {
      return _builtinUsageError('fg', selection.error!);
    }
    if (selection.jobs.isEmpty) {
      return _builtinUsageError('fg', 'no current job');
    }

    final _BackgroundJob job = selection.jobs.single;
    final _BackgroundJobStatus status = await job.refreshStatus();
    if (status != _BackgroundJobStatus.done) {
      await job.sendSignal(ProcessSignal.sigcont);
    }
    final _OutputAccumulator output = _OutputAccumulator();
    output.addStdout(utf8.encode('${job.command}\n'));
    _foregroundJob = job;
    try {
      final _ForegroundJobWaitResult waitResult = await job
          .waitForForegroundControl();
      if (waitResult.completedResult != null) {
        final DashExecutionResult result = waitResult.completedResult!;
        _jobs.remove(job.id);
        await job.dispose();
        output.addResult(result);
        return _aggregateResult(output, result);
      }

      final DashExecutionResult stoppedResult = DashExecutionResult(
        exitCode: _signalExitCode(waitResult.signal ?? ProcessSignal.sigtstp),
        stdoutBytes: const <int>[],
        stderrBytes: const <int>[],
      );
      output.addResult(stoppedResult);
      return _aggregateResult(output, stoppedResult);
    } finally {
      if (identical(_foregroundJob, job)) {
        _foregroundJob = null;
      }
    }
  }

  Future<DashExecutionResult> _builtinBg(List<String> arguments) async {
    final _ResolvedJobSelection selection = _resolveJobArguments(
      arguments,
      defaultToCurrent: true,
    );
    if (selection.error != null) {
      return _builtinUsageError('bg', selection.error!);
    }
    if (selection.jobs.isEmpty) {
      return _builtinUsageError('bg', 'no current job');
    }

    final _BackgroundJob job = selection.jobs.single;
    if (job.isDone) {
      return _builtinUsageError('bg', 'job has already completed');
    }

    final bool resumed = await job.sendSignal(ProcessSignal.sigcont);
    if (!resumed && await job.refreshStatus() != _BackgroundJobStatus.done) {
      return _builtinUsageError('bg', 'job could not be continued');
    }

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode('[${job.id}] ${job.command}\n'),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _builtinTrap(List<String> arguments) {
    if (arguments.isEmpty ||
        (arguments.length == 1 && arguments.first == '-p')) {
      return _printConfiguredTraps();
    }

    if (arguments.length == 1 && arguments.first == '-l') {
      final String output = dashTrapSignalEntries()
          .map((MapEntry<int, String> entry) => '${entry.key}) ${entry.value}')
          .join('\n');
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: utf8.encode('$output\n'),
        stderrBytes: const <int>[],
      );
    }

    int index = 0;
    bool printOnly = false;
    if (arguments.first == '-p') {
      printOnly = true;
      index = 1;
    }

    if (printOnly) {
      final List<String?> trapNames = arguments
          .sublist(index)
          .map(normalizeDashTrapName)
          .toList(growable: false);
      for (final String? trapName in trapNames) {
        if (trapName == null) {
          return _builtinUsageError('trap', 'unsupported trap');
        }
      }
      return _printConfiguredTraps(trapNames.cast<String>());
    }

    if (arguments.length < 2) {
      return _builtinUsageError('trap', 'trap action and condition required');
    }

    final String action = arguments.first;
    final Iterable<String?> trapNames = arguments
        .skip(1)
        .map(normalizeDashTrapName);
    for (final String? trapName in trapNames) {
      if (trapName == null) {
        return _builtinUsageError('trap', 'unsupported trap');
      }
      if (action == '-') {
        environment.clearTrap(trapName);
      } else {
        environment.setTrap(trapName, action);
      }
    }

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _printConfiguredTraps([Iterable<String>? names]) {
    final Map<String, String> traps = environment.trapsSnapshot();
    final Iterable<String> selected = names ?? (traps.keys.toList()..sort());
    final List<String> lines = <String>[];
    for (final String name in selected) {
      final String? action = traps[name];
      if (action == null) {
        continue;
      }
      lines.add("trap -- ${_shellQuote(action)} $name");
    }

    final String output = lines.isEmpty ? '' : '${lines.join('\n')}\n';
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode(output),
      stderrBytes: const <int>[],
    );
  }

  _ResolvedJobSelection _resolveJobArguments(
    List<String> arguments, {
    bool defaultToAll = false,
    bool defaultToCurrent = false,
  }) {
    if (arguments.isEmpty) {
      if (defaultToAll) {
        final List<_BackgroundJob> jobs = _jobs.values.toList()
          ..sort((final _BackgroundJob left, final _BackgroundJob right) {
            return left.id.compareTo(right.id);
          });
        return _ResolvedJobSelection(jobs);
      }

      if (defaultToCurrent) {
        final _BackgroundJob? current = _currentJob();
        return _ResolvedJobSelection(
          current == null
              ? const <_BackgroundJob>[]
              : <_BackgroundJob>[current],
        );
      }

      return const _ResolvedJobSelection(<_BackgroundJob>[]);
    }

    if ((defaultToCurrent || !defaultToAll) && arguments.length > 1) {
      return const _ResolvedJobSelection(
        <_BackgroundJob>[],
        error: 'only one job spec is supported',
      );
    }

    final List<_BackgroundJob> jobs = <_BackgroundJob>[];
    for (final String argument in arguments) {
      final _BackgroundJob? job = _jobForSpecifier(argument);
      if (job == null) {
        return _ResolvedJobSelection(
          <_BackgroundJob>[],
          error: 'no such job: $argument',
        );
      }
      jobs.add(job);
    }

    return _ResolvedJobSelection(jobs);
  }

  _BackgroundJob? _currentJob() {
    if (_jobs.isEmpty) {
      return null;
    }

    final List<_BackgroundJob> jobs = _jobs.values.toList()
      ..sort((final _BackgroundJob left, final _BackgroundJob right) {
        return left.id.compareTo(right.id);
      });
    for (int index = jobs.length - 1; index >= 0; index -= 1) {
      if (!jobs[index].isDone) {
        return jobs[index];
      }
    }
    return jobs.isEmpty ? null : jobs.last;
  }

  _BackgroundJob? _previousJob(_BackgroundJob? current) {
    final List<_BackgroundJob> jobs = _jobs.values.toList()
      ..sort((final _BackgroundJob left, final _BackgroundJob right) {
        return left.id.compareTo(right.id);
      });
    _BackgroundJob? previous;
    for (final _BackgroundJob job in jobs) {
      if (current != null && identical(job, current)) {
        continue;
      }
      previous = job;
    }
    return previous;
  }

  _BackgroundJob? _jobForSpecifier(String value) {
    if (value == '%' || value == '%%' || value == '%+') {
      return _currentJob();
    }

    final String jobIdText = value.startsWith('%') ? value.substring(1) : value;
    final int? jobId = int.tryParse(jobIdText);
    if (jobId == null) {
      return null;
    }

    return _jobs[jobId];
  }

  int _signalExitCode(ProcessSignal signal) {
    final int signalNumber = signal.signalNumber;
    return signalNumber <= 0 ? 128 : 128 + signalNumber;
  }

  String _formatTimingOutput({
    required Duration real,
    required Duration user,
    required Duration system,
    required bool posixFormat,
    String? timeFormat,
  }) {
    if (posixFormat) {
      return 'real ${_formatPosixTiming(real)}\n'
          'user ${_formatPosixTiming(user)}\n'
          'sys ${_formatPosixTiming(system)}\n';
    }

    if (timeFormat != null && timeFormat.isNotEmpty) {
      return _formatCustomTimingOutput(
        timeFormat,
        real: real,
        user: user,
        system: system,
      );
    }

    return 'real\t${_formatBashTiming(real)}\n'
        'user\t${_formatBashTiming(user)}\n'
        'sys\t${_formatBashTiming(system)}\n';
  }

  String _formatCustomTimingOutput(
    String format, {
    required Duration real,
    required Duration user,
    required Duration system,
  }) {
    final StringBuffer buffer = StringBuffer();
    for (int index = 0; index < format.length; index += 1) {
      final String char = format[index];
      if (char == '%' && index + 1 < format.length) {
        index += 1;
        switch (format[index]) {
          case '%':
            buffer.write('%');
          case 'R':
            buffer.write(_formatPosixTiming(real));
          case 'U':
            buffer.write(_formatPosixTiming(user));
          case 'S':
            buffer.write(_formatPosixTiming(system));
          case 'E':
            buffer.write(_formatElapsedTiming(real));
          case 'P':
            final double percent = real.inMicroseconds == 0
                ? 0
                : ((user + system).inMicroseconds / real.inMicroseconds) * 100;
            buffer.write('${percent.toStringAsFixed(1)}%');
          default:
            buffer.write('%${format[index]}');
        }
        continue;
      }

      if (char == r'\' && index + 1 < format.length) {
        index += 1;
        switch (format[index]) {
          case 'n':
            buffer.write('\n');
          case 't':
            buffer.write('\t');
          default:
            buffer.write(format[index]);
        }
        continue;
      }

      buffer.write(char);
    }
    if (!buffer.toString().endsWith('\n')) {
      buffer.write('\n');
    }
    return buffer.toString();
  }

  String _formatPosixTiming(Duration duration) {
    final double seconds =
        duration.inMicroseconds / Duration.microsecondsPerSecond;
    return seconds.toStringAsFixed(3);
  }

  String _formatElapsedTiming(Duration duration) {
    final int hours = duration.inHours;
    final int minutes = duration.inMinutes.remainder(60);
    final int wholeSeconds = duration.inSeconds;
    final int secondsPart = wholeSeconds.remainder(60);
    final int hundredths = (duration.inMilliseconds.remainder(1000) / 10)
        .floor();
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:${secondsPart.toString().padLeft(2, '0')}.${hundredths.toString().padLeft(2, '0')}';
    }
    return '$minutes:${secondsPart.toString().padLeft(2, '0')}.${hundredths.toString().padLeft(2, '0')}';
  }

  String _formatBashTiming(Duration duration) {
    final int minutes = duration.inMinutes;
    final double seconds =
        (duration - Duration(minutes: minutes)).inMicroseconds /
        Duration.microsecondsPerSecond;
    return '${minutes}m${seconds.toStringAsFixed(3)}s';
  }

  String _formatTimesDuration(Duration duration) => _formatBashTiming(duration);

  _ReadDescriptorResolution _resolveReadDescriptor({
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
    int? descriptor,
  }) {
    final int fileDescriptor = descriptor ?? 0;
    if (fileDescriptor == 0) {
      return _ReadDescriptorResolution(
        fileDescriptor: 0,
        descriptor: stdinDescriptor,
      );
    }

    if (descriptors.containsKey(fileDescriptor)) {
      return _ReadDescriptorResolution(
        fileDescriptor: fileDescriptor,
        descriptor: descriptors[fileDescriptor]!,
      );
    }

    final DashFileDescriptorResource? resource = environment
        .allocatedFileDescriptor(fileDescriptor);
    if (resource == null) {
      return _ReadDescriptorResolution.error(
        _badFileDescriptorMessage('$fileDescriptor'),
      );
    }

    return _ReadDescriptorResolution(
      fileDescriptor: fileDescriptor,
      descriptor: _RuntimeFileDescriptor.resource(resource),
    );
  }

  Future<_DescriptorLineReadResult> _readLineFromDescriptor(
    int fileDescriptor,
    _RuntimeFileDescriptor descriptor,
  ) async {
    final _BackgroundJob? coprocessJob = _coprocessJobForReadDescriptor(
      fileDescriptor,
    );
    while (true) {
      final _DescriptorLineReadResult lineRead = await _readDescriptorLine(
        fileDescriptor,
        descriptor,
      );
      if (lineRead case _DescriptorLineReadFailure()) {
        return lineRead;
      }

      final String? line = (lineRead as _DescriptorLineReadSuccess).line;
      if (line != null) {
        return lineRead;
      }

      if (coprocessJob == null) {
        break;
      }

      final _BackgroundJobStatus status = await coprocessJob.refreshStatus();
      if (status == _BackgroundJobStatus.done) {
        break;
      }

      await Future<void>.delayed(const Duration(milliseconds: 10));
    }

    if (fileDescriptor == 0 &&
        stdin.hasTerminal &&
        descriptor.kind == _RuntimeFileDescriptorKind.inputBytes) {
      return _DescriptorLineReadSuccess(stdin.readLineSync());
    }

    return const _DescriptorLineReadSuccess(null);
  }

  Future<_ReadInputResult> _readBuiltinInput({
    required _RuntimeFileDescriptor stdinDescriptor,
    required Map<int, _RuntimeFileDescriptor> descriptors,
    int? descriptor,
  }) async {
    final _ReadDescriptorResolution resolution = _resolveReadDescriptor(
      stdinDescriptor: stdinDescriptor,
      descriptors: descriptors,
      descriptor: descriptor,
    );
    if (resolution.stderrBytes != null) {
      return _ReadInputResult.error(resolution.stderrBytes!);
    }

    final _DescriptorLineReadResult lineRead = await _readLineFromDescriptor(
      resolution.fileDescriptor,
      resolution.descriptor!,
    );
    if (lineRead case _DescriptorLineReadFailure(:final stderrBytes)) {
      return _ReadInputResult.error(stderrBytes);
    }

    return _ReadInputResult(
      line: (lineRead as _DescriptorLineReadSuccess).line,
    );
  }

  List<String> _readFieldsFromLine(String line) {
    final _ExpandedWord expanded = _ExpandedWord(
      value: line,
      segments: <_ExpandedSegment>[
        _ExpandedSegment(text: line, quoted: false, splittable: true),
      ],
      processSubstitutions: const <_PreparedProcessSubstitution>[],
      preserveEmpty: false,
      stderrBytes: const <int>[],
      lastCommandSubstitutionExitCode: null,
    );
    return _applyFieldSplitting(
      expanded,
    ).map((final _ExpandedField field) => field.value).toList(growable: false);
  }

  void _assignReadVariables(List<String> names, List<String> fields) {
    final List<String> targetNames = names.isEmpty
        ? const <String>['REPLY']
        : names;
    for (final String name in targetNames) {
      if (!_isShellVariableName(name)) {
        throw DashRuntimeException('read: not a valid identifier: $name');
      }
    }

    for (int index = 0; index < targetNames.length; index += 1) {
      final String value;
      if (index >= fields.length) {
        value = '';
      } else if (index == targetNames.length - 1) {
        value = fields.sublist(index).join(' ');
      } else {
        value = fields[index];
      }
      environment.setVariable(targetNames[index], value);
    }
  }

  String _formatPrintfOutput(String format, List<String> values) {
    if (format.isEmpty) {
      return '';
    }

    final StringBuffer output = StringBuffer();
    int valueIndex = 0;
    do {
      for (int index = 0; index < format.length; index += 1) {
        final String char = format[index];
        if (char == r'\') {
          if (index + 1 >= format.length) {
            output.write(r'\');
          } else {
            output.write(
              _decodeBackslashEscapes(format.substring(index, index + 2)),
            );
            index += 1;
          }
          continue;
        }

        if (char != '%') {
          output.write(char);
          continue;
        }

        if (index + 1 >= format.length) {
          output.write('%');
          continue;
        }

        final String specifier = format[++index];
        if (specifier == '%') {
          output.write('%');
          continue;
        }

        final String value = valueIndex < values.length
            ? values[valueIndex]
            : '';
        valueIndex += 1;
        if (specifier == 's') {
          output.write(value);
        } else if (specifier == 'b') {
          output.write(_decodeBackslashEscapes(value));
        } else if (specifier == 'q') {
          output.write(_shellQuote(value));
        } else if (specifier == 'd' || specifier == 'i') {
          output.write(int.tryParse(value) ?? 0);
        } else if (specifier == 'c') {
          output.write(value.isEmpty ? '' : value[0]);
        } else {
          output.write('%$specifier');
        }
      }
    } while (values.isNotEmpty && valueIndex < values.length);

    return output.toString();
  }

  String _decodeBackslashEscapes(String value) {
    final StringBuffer buffer = StringBuffer();
    bool escaped = false;
    for (int index = 0; index < value.length; index += 1) {
      final String char = value[index];
      if (!escaped) {
        if (char == r'\') {
          escaped = true;
        } else {
          buffer.write(char);
        }
        continue;
      }

      escaped = false;
      if (char == 'n') {
        buffer.write('\n');
      } else if (char == 't') {
        buffer.write('\t');
      } else if (char == 'r') {
        buffer.write('\r');
      } else if (char == r'\') {
        buffer.write(r'\');
      } else {
        buffer.write(char);
      }
    }

    if (escaped) {
      buffer.write(r'\');
    }

    return buffer.toString();
  }

  DashExecutionResult _builtinExport(List<String> arguments) {
    bool removeExport = false;
    bool printExported = false;
    bool exportFunctions = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }

      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'n':
            removeExport = true;
          case 'p':
            printExported = true;
          case 'f':
            exportFunctions = true;
          default:
            return _builtinUsageError('export', 'unsupported option: -$option');
        }
      }

      index += 1;
    }

    if (printExported || index >= arguments.length) {
      return exportFunctions
          ? _printExportedFunctions()
          : _printExportedVariables();
    }

    for (final String argument in arguments.sublist(index)) {
      if (exportFunctions) {
        if (_parseBuiltinAssignmentArgument(argument) != null) {
          return _builtinUsageError(
            'export',
            'cannot assign to a function export target: $argument',
          );
        }

        final FunctionDefinition? definition = environment.functionNamed(
          argument,
        );
        if (definition == null) {
          return _builtinUsageError('export', '$argument: not a function');
        }

        if (removeExport) {
          environment.unmarkFunctionExported(argument);
        } else {
          environment.markFunctionExported(argument);
        }
        continue;
      }

      final _BuiltinAssignmentArgument? assignment =
          _parseBuiltinAssignmentArgument(argument);
      if (assignment != null) {
        if (removeExport) {
          return _builtinUsageError(
            'export',
            'cannot use assignment with -n: ${assignment.name}',
          );
        }

        environment.setVariable(
          assignment.name,
          assignment.value,
          exported: true,
        );
        continue;
      }

      if (!_isShellVariableName(argument)) {
        return _builtinUsageError(
          'export',
          'not a valid identifier: $argument',
        );
      }

      if (removeExport) {
        environment.unmarkExported(argument);
      } else {
        environment.markExported(argument);
      }
    }

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _builtinExit(List<String> arguments) {
    if (arguments.length > 1) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: exit: too many arguments\n'),
      );
    }

    if (arguments.isEmpty) {
      return const DashExecutionResult(
        exitCode: 0,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
        shouldExit: true,
      );
    }

    final int? exitCode = int.tryParse(arguments.first);
    if (exitCode == null) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: exit: numeric argument required\n'),
      );
    }

    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: const <int>[],
      stderrBytes: const <int>[],
      shouldExit: true,
    );
  }

  Future<DashExecutionResult> _builtinLocal(
    List<_PreparedArgumentItem> arguments,
  ) async {
    if (_functionDepth == 0) {
      return _builtinUsageError('local', 'can only be used in a function');
    }

    bool declareIndexedArray = false;
    bool declareAssociativeArray = false;
    bool declareNameref = false;
    int index = 0;

    while (index < arguments.length) {
      if (arguments[index] case _PreparedWordArgument(
        value: final String argument,
      )) {
        if (argument == '--') {
          index += 1;
          break;
        }
        if (!argument.startsWith('-') || argument == '-') {
          break;
        }

        for (final String option in argument.substring(1).split('')) {
          switch (option) {
            case 'a':
              declareIndexedArray = true;
            case 'A':
              declareAssociativeArray = true;
            case 'n':
              declareNameref = true;
            default:
              return _builtinUsageError(
                'local',
                'unsupported option: -$option',
              );
          }
        }

        index += 1;
        continue;
      } else {
        break;
      }
    }

    if ((declareIndexedArray && declareAssociativeArray) ||
        (declareIndexedArray && declareNameref) ||
        (declareAssociativeArray && declareNameref)) {
      return _builtinUsageError(
        'local',
        'cannot combine array and nameref declarations',
      );
    }

    for (final _PreparedArgumentItem item in arguments.sublist(index)) {
      if (item case _PreparedArrayLiteralArgument(
        name: final String name,
        values: final Map<String, String> values,
        entries: final List<_ExpandedArrayLiteralEntry> entries,
        associative: final bool associative,
        append: final bool append,
      )) {
        if (declareNameref) {
          return _builtinUsageError(
            'local',
            'nameref declarations require name=target',
          );
        }
        if (declareIndexedArray && associative) {
          return _builtinUsageError(
            'local',
            'associative array literals require -A',
          );
        }

        _applyArrayLiteralAssignment(
          name,
          _ExpandedArrayLiteral(
            values: values,
            entries: entries,
            associative: associative,
            processSubstitutions: const <_PreparedProcessSubstitution>[],
            stderrBytes: const <int>[],
            lastCommandSubstitutionExitCode: null,
          ),
          append: append,
          associativeOverride: declareAssociativeArray,
          local: true,
        );
        continue;
      }

      final String argument = (item as _PreparedWordArgument).value;
      final _BuiltinAssignmentArgument? assignment =
          _parseBuiltinAssignmentArgument(argument, allowArrayReference: true);
      if (declareNameref) {
        if (assignment == null ||
            !_isVariableReferenceExpression(assignment.value)) {
          return _builtinUsageError(
            'local',
            'nameref declarations require name=target',
          );
        }
        environment.declareLocalNameref(assignment.name, assignment.value);
        continue;
      }

      final String name = assignment?.name ?? argument;
      final _VariableReference? targetReference = assignment == null
          ? null
          : _parseVariableReference(assignment.name);
      final String targetName = targetReference?.name ?? name;
      final bool associativeTarget =
          declareAssociativeArray ||
          (!declareIndexedArray && environment.isAssociativeArray(targetName));
      final String? normalizedName = assignment == null
          ? (_isShellVariableName(name) ? name : null)
          : await _normalizeBuiltinAssignmentTarget(
              assignment.name,
              associative: associativeTarget,
            );
      if (normalizedName == null) {
        return _builtinUsageError('local', 'not a valid identifier: $name');
      }

      if (declareIndexedArray || declareAssociativeArray) {
        if (assignment != null) {
          final _VariableReference? reference = _parseVariableReference(
            normalizedName,
          );
          if (reference?.subscript == null) {
            return _builtinUsageError(
              'local',
              'array declarations do not support scalar assignment syntax',
            );
          }
          _assignLocalArrayElementForDeclaration(
            reference!.name,
            reference.subscript!,
            assignment.value,
            associative: declareAssociativeArray,
          );
          continue;
        }
        environment.declareLocalArray(
          normalizedName,
          associative: declareAssociativeArray,
        );
        continue;
      }

      if (assignment != null) {
        final _VariableReference? reference = _parseVariableReference(
          normalizedName,
        );
        if (reference?.subscript != null) {
          _assignLocalArrayElementForDeclaration(
            reference!.name,
            reference.subscript!,
            assignment.value,
            associative: associativeTarget,
          );
        } else {
          environment.declareLocal(
            normalizedName,
            value: assignment.value,
            assignValue: true,
          );
        }
        continue;
      }

      environment.declareLocal(normalizedName);
    }

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _builtinLoopControl(
    String name,
    DashLoopControl control,
    List<String> arguments,
  ) {
    int levels = 1;
    if (arguments.length > 1) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: $name: too many arguments\n'),
      );
    }

    if (arguments.isNotEmpty) {
      final int? parsed = int.tryParse(arguments.first);
      if (parsed == null || parsed <= 0) {
        return DashExecutionResult(
          exitCode: 1,
          stdoutBytes: const <int>[],
          stderrBytes: utf8.encode('dash: $name: numeric argument required\n'),
        );
      }
      levels = parsed;
    }

    if (_loopDepth == 0) {
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          "dash: $name: only meaningful in a 'for', 'while', or 'until' loop\n",
        ),
      );
    }

    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: const <int>[],
      stderrBytes: const <int>[],
      loopControl: control,
      loopControlLevels: levels,
    );
  }

  DashExecutionResult _builtinPwd() {
    return DashExecutionResult(
      exitCode: 0,
      stdoutBytes: utf8.encode('${environment.workingDirectory.path}\n'),
      stderrBytes: const <int>[],
    );
  }

  DashExecutionResult _builtinReturn(List<String> arguments) {
    if (_functionDepth == 0 && _sourceDepth == 0) {
      return _builtinUsageError(
        'return',
        'can only return from a function or sourced script',
      );
    }

    if (arguments.length > 1) {
      return _builtinUsageError('return', 'too many arguments');
    }

    if (arguments.isEmpty) {
      final int exitCode = int.tryParse(environment['?'] ?? '0') ?? 0;
      return DashExecutionResult(
        exitCode: _normalizeExitCode(exitCode),
        stdoutBytes: const <int>[],
        stderrBytes: const <int>[],
        shouldReturn: true,
      );
    }

    final int? exitCode = int.tryParse(arguments.first);
    if (exitCode == null) {
      return DashExecutionResult(
        exitCode: 255,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode('dash: return: numeric argument required\n'),
        shouldReturn: true,
      );
    }

    return DashExecutionResult(
      exitCode: _normalizeExitCode(exitCode),
      stdoutBytes: const <int>[],
      stderrBytes: const <int>[],
      shouldReturn: true,
    );
  }

  DashExecutionResult _builtinSet(List<String> arguments) {
    if (arguments.isEmpty) {
      final List<String> entries =
          environment
              .snapshot()
              .entries
              .map(
                (MapEntry<String, String> entry) =>
                    '${entry.key}=${entry.value}',
              )
              .toList()
            ..sort();
      final String output = entries.isEmpty ? '' : '${entries.join('\n')}\n';
      return DashExecutionResult(
        exitCode: 0,
        stdoutBytes: utf8.encode(output),
        stderrBytes: const <int>[],
      );
    }

    int index = 0;
    bool resetPositionalParameters = false;
    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        resetPositionalParameters = true;
        index += 1;
        break;
      }

      if (argument == '-o' || argument == '+o') {
        if (index + 1 >= arguments.length) {
          return _printShellOptions(restorable: argument == '+o');
        }

        final _ShellOptionDefinition? definition = _shellOptionDefinitionByName(
          arguments[index + 1],
        );
        if (definition == null) {
          return _builtinUsageError(
            'set',
            'unsupported option: ${arguments[index + 1]}',
          );
        }

        environment.setShellOption(definition.name, argument == '-o');
        index += 2;
        continue;
      }

      if ((argument.startsWith('-') || argument.startsWith('+')) &&
          argument.length > 1) {
        final bool enabled = argument.startsWith('-');
        for (final String option in argument.substring(1).split('')) {
          final _ShellOptionDefinition? definition =
              _shellOptionDefinitionByShortName(option);
          if (definition == null) {
            return _builtinUsageError(
              'set',
              'unsupported option: ${enabled ? '-' : '+'}$option',
            );
          }

          environment.setShellOption(definition.name, enabled);
        }

        index += 1;
        continue;
      }

      break;
    }

    if (resetPositionalParameters || index < arguments.length) {
      environment.setPositionalParameters(arguments.sublist(index));
    }

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _builtinShift(List<String> arguments) {
    if (arguments.length > 1) {
      return _builtinUsageError('shift', 'too many arguments');
    }

    int count = 1;
    if (arguments.isNotEmpty) {
      final int? parsed = int.tryParse(arguments.first);
      if (parsed == null || parsed < 0) {
        return _builtinUsageError('shift', 'numeric argument required');
      }
      count = parsed;
    }

    if (!environment.shiftPositionalParameters(count)) {
      return const DashExecutionResult(
        exitCode: 1,
        stdoutBytes: <int>[],
        stderrBytes: <int>[],
      );
    }

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  Future<DashExecutionResult> _builtinSource(List<String> arguments) async {
    if (arguments.isEmpty) {
      return _builtinUsageError('source', 'filename argument required');
    }

    final String? path = _resolveSourcePath(arguments.first);
    if (path == null || !File(path).existsSync()) {
      return DashExecutionResult(
        exitCode: 1,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(
          'dash: source: no such file: ${arguments.first}\n',
        ),
      );
    }

    final List<String> previousPositionalParameters = environment
        .positionalParametersSnapshot();
    final int previousSourceDepth = _sourceDepth;
    if (arguments.length > 1) {
      environment.setPositionalParameters(arguments.skip(1));
    }
    _sourceDepth = previousSourceDepth + 1;

    try {
      final Program program = _parseProgram(await File(path).readAsString());
      final DashExecutionResult result = await executeProgram(program);
      final DashExecutionResult normalized = result.shouldReturn
          ? DashExecutionResult(
              exitCode: result.exitCode,
              stdoutBytes: result.stdoutBytes,
              stderrBytes: result.stderrBytes,
              outputChunks: result.orderedOutputChunks,
              shouldExit: result.shouldExit,
              suppressesErrexit: result.suppressesErrexit,
              loopControl: result.loopControl,
              loopControlLevels: result.loopControlLevels,
            )
          : result;
      return _appendReturnTrap(normalized);
    } finally {
      _sourceDepth = previousSourceDepth;
      if (arguments.length > 1) {
        environment.setPositionalParameters(previousPositionalParameters);
      }
    }
  }

  DashExecutionResult _builtinTest(
    List<String> arguments, {
    bool bracketed = false,
  }) {
    final String name = bracketed ? '[' : 'test';
    final List<String> testArguments;
    if (bracketed) {
      if (arguments.isEmpty || arguments.last != ']') {
        return DashExecutionResult(
          exitCode: 2,
          stdoutBytes: const <int>[],
          stderrBytes: utf8.encode('dash: [: missing "]"\n'),
        );
      }
      testArguments = arguments.sublist(0, arguments.length - 1);
    } else {
      testArguments = arguments;
    }

    final _TestEvaluation evaluation = _evaluateTestArguments(
      testArguments,
      commandName: name,
    );
    if (evaluation.errorMessage != null) {
      return DashExecutionResult(
        exitCode: 2,
        stdoutBytes: const <int>[],
        stderrBytes: utf8.encode(evaluation.errorMessage!),
      );
    }

    return DashExecutionResult(
      exitCode: evaluation.value ? 0 : 1,
      stdoutBytes: const <int>[],
      stderrBytes: const <int>[],
    );
  }

  Future<_ConditionalEvaluationResult> _evaluateConditional(
    String source, {
    Map<String, String>? visibleVariables,
  }) async {
    final List<String> tokens = _tokenizeConditionalExpression(source);
    final _ConditionalCursor cursor = _ConditionalCursor(tokens);
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    late Future<bool> Function() parsePrimary;
    late Future<bool> Function() parseAnd;
    late Future<bool> Function() parseOr;

    Future<_ExpandedWord> expandOperand(String token) async {
      final _ExpandedWord expanded = await _expandWord(
        DashLexer.parseFragment(token),
        visibleVariables: visibleVariables,
      );
      stderrBuilder.add(expanded.stderrBytes);
      return expanded;
    }

    parsePrimary = () async {
      if (cursor.match('(')) {
        final bool value = await parseOr();
        cursor.consume(')', 'expected ")"');
        return value;
      }

      if (cursor.match('!')) {
        return !(await parsePrimary());
      }

      if (cursor.isAtEnd) {
        throw const _ConditionalSyntaxException('missing conditional operand');
      }

      final String first = cursor.advance();
      if (_isConditionalUnaryOperator(first)) {
        if (cursor.isAtEnd) {
          throw _ConditionalSyntaxException('missing operand after "$first"');
        }
        final _ExpandedWord operand = await expandOperand(cursor.advance());
        return _evaluateUnaryTest(operator: first, operand: operand.value);
      }

      if (cursor.isAtEnd ||
          cursor.peek == ')' ||
          cursor.peek == '&&' ||
          cursor.peek == '||') {
        final _ExpandedWord operand = await expandOperand(first);
        return operand.value.isNotEmpty;
      }

      final String operator = cursor.advance();
      if (!_isConditionalBinaryOperator(operator)) {
        throw _ConditionalSyntaxException('unexpected token: $operator');
      }
      if (cursor.isAtEnd) {
        throw _ConditionalSyntaxException(
          'missing right-hand operand after "$operator"',
        );
      }

      final _ExpandedWord left = await expandOperand(first);
      final _ExpandedWord right = await expandOperand(cursor.advance());
      return _evaluateConditionalBinary(
        operator: operator,
        left: left,
        right: right,
      );
    };

    parseAnd = () async {
      bool value = await parsePrimary();
      while (cursor.match('&&')) {
        final bool right = await parsePrimary();
        value = value && right;
      }
      return value;
    };

    parseOr = () async {
      bool value = await parseAnd();
      while (cursor.match('||')) {
        final bool right = await parseAnd();
        value = value || right;
      }
      return value;
    };

    final bool value = await parseOr();
    if (!cursor.isAtEnd) {
      throw _ConditionalSyntaxException('unexpected token: ${cursor.peek}');
    }

    return _ConditionalEvaluationResult(
      value: value,
      stderrBytes: stderrBuilder.takeBytes(),
    );
  }

  List<String> _tokenizeConditionalExpression(String source) {
    final List<String> tokens = <String>[];
    final StringBuffer buffer = StringBuffer();
    bool inSingleQuotes = false;
    bool inDoubleQuotes = false;
    bool escaped = false;

    void flush() {
      if (buffer.isEmpty) {
        return;
      }
      tokens.add(buffer.toString());
      buffer.clear();
    }

    bool startsWith(String value, int index) =>
        index + value.length <= source.length &&
        source.substring(index, index + value.length) == value;

    for (int index = 0; index < source.length; index += 1) {
      final String char = source[index];

      if (escaped) {
        buffer.write(char);
        escaped = false;
        continue;
      }

      if (inSingleQuotes) {
        buffer.write(char);
        if (char == "'") {
          inSingleQuotes = false;
        }
        continue;
      }

      if (inDoubleQuotes) {
        buffer.write(char);
        if (char == r'\') {
          escaped = true;
          continue;
        }
        if (char == '"') {
          inDoubleQuotes = false;
        }
        continue;
      }

      if (char == r'\') {
        buffer.write(char);
        escaped = true;
        continue;
      }

      if (char == "'") {
        buffer.write(char);
        inSingleQuotes = true;
        continue;
      }

      if (char == '"') {
        buffer.write(char);
        inDoubleQuotes = true;
        continue;
      }

      if (char == ' ' || char == '\t' || char == '\n' || char == '\r') {
        flush();
        continue;
      }

      bool matchedOperator = false;
      for (final String operator in const <String>[
        '&&',
        '||',
        '==',
        '!=',
        '=~',
      ]) {
        if (startsWith(operator, index)) {
          flush();
          tokens.add(operator);
          index += operator.length - 1;
          matchedOperator = true;
          break;
        }
      }
      if (matchedOperator) {
        continue;
      }

      if (char == '(' ||
          char == ')' ||
          char == '!' ||
          char == '<' ||
          char == '>' ||
          char == '=') {
        flush();
        tokens.add(char);
        continue;
      }

      buffer.write(char);
    }

    flush();
    return tokens;
  }

  bool _isConditionalUnaryOperator(String value) => const <String>{
    '-n',
    '-z',
    '-e',
    '-f',
    '-d',
    '-s',
    '-r',
    '-w',
    '-x',
    '-h',
    '-L',
    '-p',
    '-S',
    '-b',
    '-c',
    '-u',
    '-g',
    '-k',
    '-N',
    '-O',
    '-G',
    '-R',
    '-v',
    '-t',
    '-o',
  }.contains(value);

  bool _isConditionalBinaryOperator(String value) => const <String>{
    '=',
    '==',
    '!=',
    '=~',
    '<',
    '>',
    '-eq',
    '-ne',
    '-gt',
    '-ge',
    '-lt',
    '-le',
    '-nt',
    '-ot',
    '-ef',
  }.contains(value);

  bool _evaluateConditionalBinary({
    required String operator,
    required _ExpandedWord left,
    required _ExpandedWord right,
  }) {
    switch (operator) {
      case '=':
      case '==':
        return _compileShellPattern(
          _buildPatternText(right.segments),
          pathMode: false,
        ).hasMatch(left.value);
      case '!=':
        return !_compileShellPattern(
          _buildPatternText(right.segments),
          pathMode: false,
        ).hasMatch(left.value);
      case '=~':
        return RegExp(right.value).hasMatch(left.value);
      case '<':
        return left.value.compareTo(right.value) < 0;
      case '>':
        return left.value.compareTo(right.value) > 0;
      default:
        return _evaluateBinaryTest(
          operator: operator,
          left: left.value,
          right: right.value,
        );
    }
  }

  Future<_ArithmeticEvaluationResult> _evaluateArithmetic(
    String source, {
    Map<String, String>? visibleVariables,
  }) async {
    final _ArithmeticCursor cursor = _ArithmeticCursor(
      _tokenizeArithmeticExpression(source),
    );
    late _ArithmeticValue Function() parsePrimary;
    late _ArithmeticValue Function() parsePostfix;
    late _ArithmeticValue Function() parseUnary;
    late _ArithmeticValue Function() parseMultiplicative;
    late _ArithmeticValue Function() parseAdditive;
    late _ArithmeticValue Function() parseShift;
    late _ArithmeticValue Function() parseRelational;
    late _ArithmeticValue Function() parseEquality;
    late _ArithmeticValue Function() parseBitwiseAnd;
    late _ArithmeticValue Function() parseBitwiseXor;
    late _ArithmeticValue Function() parseBitwiseOr;
    late _ArithmeticValue Function() parseLogicalAnd;
    late _ArithmeticValue Function() parseLogicalOr;
    late _ArithmeticValue Function() parseConditional;
    late _ArithmeticValue Function() parseAssignment;
    late _ArithmeticValue Function() parseComma;

    parsePrimary = () {
      if (cursor.match('(')) {
        final _ArithmeticValue value = parseComma();
        cursor.consume(')', 'expected ")"');
        return _ArithmeticValue.literal(value.value);
      }

      if (cursor.isAtEnd) {
        throw const _ArithmeticSyntaxException('missing arithmetic operand');
      }

      return _resolveArithmeticToken(
        cursor.advance(),
        visibleVariables: visibleVariables,
      );
    };

    parsePostfix = () {
      _ArithmeticValue value = parsePrimary();
      while (true) {
        if (cursor.match('++')) {
          if (value.reference == null) {
            throw const _ArithmeticSyntaxException(
              'postfix ++ requires an assignable operand',
            );
          }
          final int current = value.value;
          _assignArithmeticReference(
            value.reference!,
            current + 1,
            visibleVariables: visibleVariables,
          );
          value = _ArithmeticValue.literal(current);
          continue;
        }

        if (cursor.match('--')) {
          if (value.reference == null) {
            throw const _ArithmeticSyntaxException(
              'postfix -- requires an assignable operand',
            );
          }
          final int current = value.value;
          _assignArithmeticReference(
            value.reference!,
            current - 1,
            visibleVariables: visibleVariables,
          );
          value = _ArithmeticValue.literal(current);
          continue;
        }

        return value;
      }
    };

    parseUnary = () {
      if (cursor.match('++')) {
        final _ArithmeticValue operand = parseUnary();
        if (operand.reference == null) {
          throw const _ArithmeticSyntaxException(
            'prefix ++ requires an assignable operand',
          );
        }
        final int updated = operand.value + 1;
        _assignArithmeticReference(
          operand.reference!,
          updated,
          visibleVariables: visibleVariables,
        );
        return _ArithmeticValue.literal(updated);
      }

      if (cursor.match('--')) {
        final _ArithmeticValue operand = parseUnary();
        if (operand.reference == null) {
          throw const _ArithmeticSyntaxException(
            'prefix -- requires an assignable operand',
          );
        }
        final int updated = operand.value - 1;
        _assignArithmeticReference(
          operand.reference!,
          updated,
          visibleVariables: visibleVariables,
        );
        return _ArithmeticValue.literal(updated);
      }

      if (cursor.match('+')) {
        return _ArithmeticValue.literal(parseUnary().value);
      }

      if (cursor.match('-')) {
        return _ArithmeticValue.literal(-parseUnary().value);
      }

      if (cursor.match('!')) {
        return _ArithmeticValue.literal(parseUnary().value == 0 ? 1 : 0);
      }

      if (cursor.match('~')) {
        return _ArithmeticValue.literal(~parseUnary().value);
      }

      return parsePostfix();
    };

    parseMultiplicative = () {
      _ArithmeticValue value = parseUnary();
      while (!cursor.isAtEnd) {
        if (cursor.match('*')) {
          value = _ArithmeticValue.literal(value.value * parseUnary().value);
          continue;
        }
        if (cursor.match('/')) {
          final int divisor = parseUnary().value;
          if (divisor == 0) {
            throw const _ArithmeticSyntaxException('division by 0');
          }
          value = _ArithmeticValue.literal(value.value ~/ divisor);
          continue;
        }
        if (cursor.match('%')) {
          final int divisor = parseUnary().value;
          if (divisor == 0) {
            throw const _ArithmeticSyntaxException('division by 0');
          }
          value = _ArithmeticValue.literal(value.value % divisor);
          continue;
        }
        break;
      }
      return value;
    };

    parseAdditive = () {
      _ArithmeticValue value = parseMultiplicative();
      while (!cursor.isAtEnd) {
        if (cursor.match('+')) {
          value = _ArithmeticValue.literal(
            value.value + parseMultiplicative().value,
          );
          continue;
        }
        if (cursor.match('-')) {
          value = _ArithmeticValue.literal(
            value.value - parseMultiplicative().value,
          );
          continue;
        }
        break;
      }
      return value;
    };

    parseShift = () {
      _ArithmeticValue value = parseAdditive();
      while (!cursor.isAtEnd) {
        if (cursor.match('<<')) {
          value = _ArithmeticValue.literal(
            value.value << parseAdditive().value,
          );
          continue;
        }
        if (cursor.match('>>')) {
          value = _ArithmeticValue.literal(
            value.value >> parseAdditive().value,
          );
          continue;
        }
        break;
      }
      return value;
    };

    parseRelational = () {
      _ArithmeticValue value = parseShift();
      while (!cursor.isAtEnd) {
        if (cursor.match('<')) {
          value = _ArithmeticValue.literal(
            value.value < parseShift().value ? 1 : 0,
          );
          continue;
        }
        if (cursor.match('<=')) {
          value = _ArithmeticValue.literal(
            value.value <= parseShift().value ? 1 : 0,
          );
          continue;
        }
        if (cursor.match('>')) {
          value = _ArithmeticValue.literal(
            value.value > parseShift().value ? 1 : 0,
          );
          continue;
        }
        if (cursor.match('>=')) {
          value = _ArithmeticValue.literal(
            value.value >= parseShift().value ? 1 : 0,
          );
          continue;
        }
        break;
      }
      return value;
    };

    parseEquality = () {
      _ArithmeticValue value = parseRelational();
      while (!cursor.isAtEnd) {
        if (cursor.match('==')) {
          value = _ArithmeticValue.literal(
            value.value == parseRelational().value ? 1 : 0,
          );
          continue;
        }
        if (cursor.match('!=')) {
          value = _ArithmeticValue.literal(
            value.value != parseRelational().value ? 1 : 0,
          );
          continue;
        }
        break;
      }
      return value;
    };

    parseBitwiseAnd = () {
      _ArithmeticValue value = parseEquality();
      while (!cursor.isAtEnd && cursor.peek == '&') {
        cursor.advance();
        value = _ArithmeticValue.literal(value.value & parseEquality().value);
      }
      return value;
    };

    parseBitwiseXor = () {
      _ArithmeticValue value = parseBitwiseAnd();
      while (cursor.match('^')) {
        value = _ArithmeticValue.literal(value.value ^ parseBitwiseAnd().value);
      }
      return value;
    };

    parseBitwiseOr = () {
      _ArithmeticValue value = parseBitwiseXor();
      while (!cursor.isAtEnd && cursor.peek == '|') {
        cursor.advance();
        value = _ArithmeticValue.literal(value.value | parseBitwiseXor().value);
      }
      return value;
    };

    parseLogicalAnd = () {
      _ArithmeticValue value = parseBitwiseOr();
      while (cursor.match('&&')) {
        final _ArithmeticValue right = parseBitwiseOr();
        value = _ArithmeticValue.literal(
          value.value != 0 && right.value != 0 ? 1 : 0,
        );
      }
      return value;
    };

    parseLogicalOr = () {
      _ArithmeticValue value = parseLogicalAnd();
      while (cursor.match('||')) {
        final _ArithmeticValue right = parseLogicalAnd();
        value = _ArithmeticValue.literal(
          value.value != 0 || right.value != 0 ? 1 : 0,
        );
      }
      return value;
    };

    parseConditional = () {
      final _ArithmeticValue condition = parseLogicalOr();
      if (!cursor.match('?')) {
        return condition;
      }

      final _ArithmeticValue whenTrue = parseAssignment();
      cursor.consume(':', 'expected ":" in conditional expression');
      final _ArithmeticValue whenFalse = parseConditional();
      return _ArithmeticValue.literal(
        condition.value != 0 ? whenTrue.value : whenFalse.value,
      );
    };

    parseAssignment = () {
      final _ArithmeticValue value = parseConditional();
      if (cursor.isAtEnd || !_isArithmeticAssignmentOperator(cursor.peek)) {
        return value;
      }

      final String operator = cursor.advance();
      if (value.reference == null) {
        throw _ArithmeticSyntaxException(
          'operator "$operator" requires an assignable operand',
        );
      }

      final _ArithmeticValue right = parseAssignment();
      final int assigned = _applyArithmeticAssignment(
        operator,
        currentValue: value.value,
        rightValue: right.value,
      );
      _assignArithmeticReference(
        value.reference!,
        assigned,
        visibleVariables: visibleVariables,
      );
      return _ArithmeticValue.literal(assigned);
    };

    parseComma = () {
      _ArithmeticValue value = parseAssignment();
      while (cursor.match(',')) {
        value = parseAssignment();
      }
      return value;
    };

    final _ArithmeticValue value = parseComma();
    if (!cursor.isAtEnd) {
      throw _ArithmeticSyntaxException('unexpected token: ${cursor.peek}');
    }

    return _ArithmeticEvaluationResult(
      value: value.value,
      stderrBytes: const <int>[],
    );
  }

  List<String> _tokenizeArithmeticExpression(String source) {
    final List<String> tokens = <String>[];

    bool startsWith(String value, int index) =>
        index + value.length <= source.length &&
        source.substring(index, index + value.length) == value;

    int index = 0;
    while (index < source.length) {
      final String char = source[index];
      if (char == ' ' || char == '\t' || char == '\n' || char == '\r') {
        index += 1;
        continue;
      }

      if (_isDigit(char)) {
        int end = index + 1;
        while (end < source.length && _isDigit(source[end])) {
          end += 1;
        }
        tokens.add(source.substring(index, end));
        index = end;
        continue;
      }

      if (char == r'$') {
        if (index + 1 < source.length && source[index + 1] == '{') {
          int end = index + 2;
          int depth = 1;
          while (end < source.length && depth > 0) {
            if (source[end] == '{') {
              depth += 1;
            } else if (source[end] == '}') {
              depth -= 1;
            }
            end += 1;
          }
          if (depth != 0) {
            throw const _ArithmeticSyntaxException(
              'unterminated parameter expansion',
            );
          }
          tokens.add(source.substring(index, end));
          index = end;
          continue;
        }

        int end = index + 1;
        if (end < source.length &&
            (_isVariableStart(source[end]) || _isDigit(source[end]))) {
          end += 1;
          while (end < source.length && _isVariableBody(source[end])) {
            end += 1;
          }
          tokens.add(source.substring(index, end));
          index = end;
          continue;
        }
      }

      if (_isVariableStart(char)) {
        int end = index + 1;
        while (end < source.length && _isVariableBody(source[end])) {
          end += 1;
        }
        if (end < source.length && source[end] == '[') {
          int close = end + 1;
          while (close < source.length && source[close] != ']') {
            close += 1;
          }
          if (close >= source.length) {
            throw const _ArithmeticSyntaxException(
              'unterminated array subscript',
            );
          }
          end = close + 1;
        }
        tokens.add(source.substring(index, end));
        index = end;
        continue;
      }

      bool matched = false;
      for (final String operator in const <String>[
        '>>=',
        '<<=',
        '++',
        '--',
        '+=',
        '-=',
        '*=',
        '/=',
        '%=',
        '&=',
        '^=',
        '|=',
        '||',
        '&&',
        '==',
        '!=',
        '<=',
        '>=',
        '<<',
        '>>',
      ]) {
        if (startsWith(operator, index)) {
          tokens.add(operator);
          index += operator.length;
          matched = true;
          break;
        }
      }
      if (matched) {
        continue;
      }

      if (const <String>[
        '(',
        ')',
        '?',
        ':',
        ',',
        '=',
        '+',
        '-',
        '*',
        '/',
        '%',
        '<',
        '>',
        '!',
        '~',
        '&',
        '|',
        '^',
      ].contains(char)) {
        tokens.add(char);
        index += 1;
        continue;
      }

      throw _ArithmeticSyntaxException('unexpected character: $char');
    }

    return tokens;
  }

  _ArithmeticValue _resolveArithmeticToken(
    String token, {
    Map<String, String>? visibleVariables,
  }) {
    if (RegExp(r'^[0-9]+$').hasMatch(token)) {
      return _ArithmeticValue.literal(int.parse(token));
    }

    bool assignable = false;
    String lookup = token;
    if (token.startsWith(r'${') && token.endsWith('}')) {
      lookup = token.substring(2, token.length - 1);
    } else if (token.startsWith(r'$')) {
      lookup = token.substring(1);
    } else if (_isShellVariableName(token) ||
        _isVariableReferenceExpression(token)) {
      assignable = true;
    }

    if (!_isShellVariableName(lookup) &&
        !_isVariableReferenceExpression(lookup)) {
      throw _ArithmeticSyntaxException('unexpected token: $token');
    }

    final _ResolvedParameterValue resolved = _resolveParameterValue(
      lookup,
      visibleVariables: visibleVariables,
    );
    final int value = int.tryParse(resolved.value.trim()) ?? 0;
    return _ArithmeticValue(
      value: value,
      reference: assignable ? _ArithmeticReference(lookup) : null,
    );
  }

  bool _isArithmeticAssignmentOperator(String value) => const <String>{
    '=',
    '+=',
    '-=',
    '*=',
    '/=',
    '%=',
    '<<=',
    '>>=',
    '&=',
    '^=',
    '|=',
  }.contains(value);

  int _applyArithmeticAssignment(
    String operator, {
    required int currentValue,
    required int rightValue,
  }) {
    switch (operator) {
      case '=':
        return rightValue;
      case '+=':
        return currentValue + rightValue;
      case '-=':
        return currentValue - rightValue;
      case '*=':
        return currentValue * rightValue;
      case '/=':
        if (rightValue == 0) {
          throw const _ArithmeticSyntaxException('division by 0');
        }
        return currentValue ~/ rightValue;
      case '%=':
        if (rightValue == 0) {
          throw const _ArithmeticSyntaxException('division by 0');
        }
        return currentValue % rightValue;
      case '<<=':
        return currentValue << rightValue;
      case '>>=':
        return currentValue >> rightValue;
      case '&=':
        return currentValue & rightValue;
      case '^=':
        return currentValue ^ rightValue;
      case '|=':
        return currentValue | rightValue;
    }

    throw _ArithmeticSyntaxException(
      'unsupported assignment operator: $operator',
    );
  }

  void _assignArithmeticReference(
    _ArithmeticReference reference,
    int value, {
    Map<String, String>? visibleVariables,
  }) {
    if (visibleVariables != null &&
        _isShellVariableName(reference.name) &&
        visibleVariables.containsKey(reference.name)) {
      visibleVariables[reference.name] = '$value';
      return;
    }

    environment.setVariable(reference.name, '$value');
  }

  Future<DashExecutionResult> _builtinUnset(List<String> arguments) async {
    bool unsetFunctions = false;
    bool unsetVariables = false;
    int index = 0;

    while (index < arguments.length) {
      final String argument = arguments[index];
      if (argument == '--') {
        index += 1;
        break;
      }

      if (!argument.startsWith('-') || argument == '-') {
        break;
      }

      for (final String option in argument.substring(1).split('')) {
        switch (option) {
          case 'f':
            unsetFunctions = true;
          case 'v':
            unsetVariables = true;
          default:
            return _builtinUsageError('unset', 'unsupported option: -$option');
        }
      }

      index += 1;
    }

    if (unsetFunctions && unsetVariables) {
      return _builtinUsageError(
        'unset',
        'cannot simultaneously unset a function and a variable',
      );
    }

    for (final String name in arguments.sublist(index)) {
      if (!_isVariableReferenceExpression(name)) {
        return _builtinUsageError('unset', 'not a valid identifier: $name');
      }
      final _VariableReference? reference = _parseVariableReference(name);
      if (reference == null) {
        return _builtinUsageError('unset', 'not a valid identifier: $name');
      }

      final bool unsetsWholeArray =
          reference.subscript == '@' || reference.subscript == '*';
      final String normalizedName;
      if (reference.subscript == null || unsetsWholeArray) {
        normalizedName = reference.name;
      } else if (environment.isAssociativeArray(reference.name)) {
        normalizedName = '${reference.name}[${reference.subscript!}]';
      } else if (environment.hasIndexedArray(reference.name) ||
          !environment.containsVariable(reference.name)) {
        final String normalizedSubscript =
            await _normalizeArraySubscriptLiteral(
              reference.name,
              reference.subscript!,
              associative: false,
            );
        normalizedName = '${reference.name}[$normalizedSubscript]';
      } else {
        return _builtinUsageError(
          'unset',
          '${reference.name}: not an array variable',
        );
      }

      if (unsetFunctions) {
        environment.undefineFunction(normalizedName);
        continue;
      }

      if (unsetVariables) {
        environment.unsetVariable(normalizedName);
        continue;
      }

      if (reference.subscript != null) {
        environment.unsetVariable(normalizedName);
        continue;
      }

      if (environment.containsVariable(normalizedName)) {
        environment.unsetVariable(normalizedName);
      } else {
        environment.undefineFunction(normalizedName);
      }
    }

    return const DashExecutionResult(
      exitCode: 0,
      stdoutBytes: <int>[],
      stderrBytes: <int>[],
    );
  }

  DashExecutionResult _builtinUsageError(String name, String message) {
    return DashExecutionResult(
      exitCode: 1,
      stdoutBytes: const <int>[],
      stderrBytes: utf8.encode('dash: $name: $message\n'),
    );
  }

  Future<_ExpandedWord> _expandWord(
    Word word, {
    Map<String, String>? visibleVariables,
  }) async {
    final List<_ExpandedSegment> segments = <_ExpandedSegment>[];
    List<_ExpandedField>? argumentFields;
    final List<_PreparedProcessSubstitution> processSubstitutions =
        <_PreparedProcessSubstitution>[];
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    int? lastCommandSubstitutionExitCode;
    bool preserveEmpty = false;

    void appendPartText(
      String text, {
      required bool quoted,
      required bool splittable,
      bool updateArgumentFields = true,
    }) {
      _appendExpandedSegment(
        segments,
        text,
        quoted: quoted,
        splittable: splittable,
      );
      if (updateArgumentFields && argumentFields != null && text.isNotEmpty) {
        argumentFields = _appendSegmentsToLastField(
          argumentFields!,
          <_ExpandedSegment>[
            _ExpandedSegment(
              text: text,
              quoted: quoted,
              splittable: splittable,
            ),
          ],
        );
      }
    }

    void appendPartSegments(
      List<_ExpandedSegment> partSegments, {
      bool updateArgumentFields = true,
    }) {
      for (final _ExpandedSegment segment in partSegments) {
        appendPartText(
          segment.text,
          quoted: segment.quoted,
          splittable: segment.splittable,
          updateArgumentFields: updateArgumentFields,
        );
      }
    }

    void mergeArgumentFields(List<_ExpandedField> fields) {
      if (fields.isEmpty) {
        if (argumentFields == null) {
          if (word.parts.length > 1) {
            argumentFields = _prependSegmentsToFirstField(
              const <_ExpandedField>[
                _ExpandedField(
                  segments: <_ExpandedSegment>[],
                  preserveEmpty: false,
                ),
              ],
              segments,
            );
          } else {
            argumentFields = const <_ExpandedField>[];
          }
        }
        return;
      }

      if (argumentFields == null) {
        argumentFields = _prependSegmentsToFirstField(fields, segments);
        return;
      }

      argumentFields = _mergeExpandedFieldLists(argumentFields!, fields);
    }

    for (int partIndex = 0; partIndex < word.parts.length; partIndex += 1) {
      final WordPart part = word.parts[partIndex];
      switch (part) {
        case LiteralPart(text: final String text, quoted: final bool quoted):
          final String expandedText = !quoted && partIndex == 0
              ? _expandLeadingTilde(text)
              : text;
          if (quoted) {
            preserveEmpty = true;
          }
          appendPartText(expandedText, quoted: quoted, splittable: false);
        case VariablePart(name: final String name, quoted: final bool quoted):
          if (quoted) {
            preserveEmpty = true;
          }
          final _ResolvedParameterValue resolved = _resolveParameterValue(
            name,
            visibleVariables: visibleVariables,
          );
          _throwIfNounsetViolation(name, resolved);
          appendPartText(resolved.value, quoted: quoted, splittable: !quoted);
        case ParameterExpansionPart(
          body: final String body,
          quoted: final bool quoted,
        ):
          if (quoted) {
            preserveEmpty = true;
          }
          final _ParameterExpansionResult result = await _expandParameterPart(
            body,
            quoted: quoted,
            visibleVariables: visibleVariables,
          );
          stderrBuilder.add(result.stderrBytes);
          lastCommandSubstitutionExitCode = result.mergeInto(
            lastCommandSubstitutionExitCode,
          );
          processSubstitutions.addAll(result.processSubstitutions);
          if (result.argumentFields != null) {
            mergeArgumentFields(result.argumentFields!);
          }
          appendPartText(
            result.value,
            quoted: quoted,
            splittable: !quoted,
            updateArgumentFields: result.argumentFields == null,
          );
        case CommandSubstitutionPart(
          source: final String source,
          quoted: final bool quoted,
        ):
          if (quoted) {
            preserveEmpty = true;
          }
          final _CommandSubstitutionResult result =
              await _executeCommandSubstitution(
                source,
                visibleVariables: visibleVariables,
              );
          stderrBuilder.add(result.stderrBytes);
          lastCommandSubstitutionExitCode = result.exitCode;
          appendPartText(
            _stripTrailingNewlines(result.stdoutText),
            quoted: quoted,
            splittable: !quoted,
          );
        case ArithmeticExpansionPart(
          source: final String source,
          quoted: final bool quoted,
        ):
          if (quoted) {
            preserveEmpty = true;
          }
          final _ArithmeticEvaluationResult result = await _evaluateArithmetic(
            source,
            visibleVariables: visibleVariables,
          );
          stderrBuilder.add(result.stderrBytes);
          appendPartText(
            '${result.value}',
            quoted: quoted,
            splittable: !quoted,
          );
        case LocaleTranslationPart(source: final String source):
          preserveEmpty = true;
          final _ExpandedWord translated = await _expandLocaleTranslation(
            source,
            visibleVariables: visibleVariables,
          );
          stderrBuilder.add(translated.stderrBytes);
          lastCommandSubstitutionExitCode = translated.mergeInto(
            lastCommandSubstitutionExitCode,
          );
          processSubstitutions.addAll(translated.processSubstitutions);
          if (translated.argumentFields != null) {
            mergeArgumentFields(translated.argumentFields!);
          }
          appendPartSegments(
            translated.segments,
            updateArgumentFields: translated.argumentFields == null,
          );
        case ProcessSubstitutionPart(
          source: final String source,
          kind: final ProcessSubstitutionKind kind,
        ):
          final _ExpandedProcessSubstitutionResult result =
              await _expandProcessSubstitution(
                source,
                kind: kind,
                visibleVariables: visibleVariables,
              );
          stderrBuilder.add(result.stderrBytes);
          processSubstitutions.add(result.processSubstitution);
          appendPartText(result.path, quoted: false, splittable: false);
      }
    }

    final String value = segments
        .map((final _ExpandedSegment segment) => segment.text)
        .join();

    return _ExpandedWord(
      value: value,
      segments: segments,
      argumentFields: argumentFields,
      processSubstitutions: processSubstitutions,
      preserveEmpty: preserveEmpty,
      stderrBytes: stderrBuilder.takeBytes(),
      lastCommandSubstitutionExitCode: lastCommandSubstitutionExitCode,
    );
  }

  Future<_ExpandedArrayLiteral> _expandArrayLiteral(
    ArrayLiteral literal, {
    Map<String, String>? visibleVariables,
  }) async {
    final Map<String, String> values = <String, String>{};
    final List<_ExpandedArrayLiteralEntry> entries =
        <_ExpandedArrayLiteralEntry>[];
    final List<_PreparedProcessSubstitution> processSubstitutions =
        <_PreparedProcessSubstitution>[];
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    int? lastCommandSubstitutionExitCode;
    int nextIndex = 0;
    bool associative = false;

    for (final Word element in literal.elements) {
      final _ArrayLiteralEntry entry = _splitArrayLiteralElement(element);
      final _ExpandedWord expanded = await _expandWord(
        entry.value,
        visibleVariables: visibleVariables,
      );
      stderrBuilder.add(expanded.stderrBytes);
      lastCommandSubstitutionExitCode = expanded.mergeInto(
        lastCommandSubstitutionExitCode,
      );
      processSubstitutions.addAll(expanded.processSubstitutions);

      final String key;
      if (entry.key != null) {
        key = entry.key!;
        final int? numericIndex = int.tryParse(key);
        if (numericIndex == null) {
          associative = true;
        } else if (numericIndex >= nextIndex) {
          nextIndex = numericIndex + 1;
        }
      } else {
        if (associative) {
          throw const DashRuntimeException(
            'Associative array literals require explicit [key]=value entries',
          );
        }
        key = '$nextIndex';
        nextIndex += 1;
      }

      entries.add(
        _ExpandedArrayLiteralEntry(key: entry.key, value: expanded.value),
      );
      values[key] = expanded.value;
    }

    return _ExpandedArrayLiteral(
      values: values,
      entries: entries,
      associative: associative,
      processSubstitutions: processSubstitutions,
      stderrBytes: stderrBuilder.takeBytes(),
      lastCommandSubstitutionExitCode: lastCommandSubstitutionExitCode,
    );
  }

  _ArrayLiteralEntry _splitArrayLiteralElement(Word word) {
    if (word.parts.isEmpty) {
      return const _ArrayLiteralEntry(key: null, value: Word(<WordPart>[]));
    }

    final WordPart firstPart = word.parts.first;
    if (firstPart is! LiteralPart || !firstPart.text.startsWith('[')) {
      return _ArrayLiteralEntry(key: null, value: word);
    }

    final StringBuffer keyBuffer = StringBuffer();
    final List<WordPart> valueParts = <WordPart>[];
    bool keyClosed = false;

    for (int partIndex = 0; partIndex < word.parts.length; partIndex += 1) {
      final WordPart part = word.parts[partIndex];
      if (keyClosed) {
        valueParts.add(part);
        continue;
      }

      if (part is! LiteralPart) {
        throw const DashRuntimeException(
          'Array literal keys must be literal text',
        );
      }

      int scan = partIndex == 0 ? 1 : 0;
      final String text = part.text;
      while (scan < text.length) {
        if (scan + 1 < text.length &&
            text[scan] == ']' &&
            text[scan + 1] == '=') {
          keyClosed = true;
          final String remainder = text.substring(scan + 2);
          if (remainder.isNotEmpty) {
            valueParts.add(LiteralPart(remainder, quoted: part.quoted));
          }
          break;
        }

        keyBuffer.write(text[scan]);
        scan += 1;
      }
    }

    if (!keyClosed) {
      throw const DashRuntimeException(
        'Invalid associative array literal entry',
      );
    }

    return _ArrayLiteralEntry(
      key: keyBuffer.toString(),
      value: valueParts.isEmpty
          ? const Word(<WordPart>[LiteralPart('')])
          : Word(valueParts),
    );
  }

  Future<_CommandSubstitutionResult> _executeCommandSubstitution(
    String source, {
    Map<String, String>? visibleVariables,
  }) async {
    final DashEnvironment childEnvironment = _forkEnvironment(
      visibleVariables: visibleVariables,
    );
    final DashInterpreter childInterpreter = DashInterpreter(
      childEnvironment,
      loopDepth: 0,
      functionDepth: _functionDepth,
      sourceDepth: _sourceDepth,
      processRegistrar: _processRegistrar,
      sessionState: _sessionState.fork(),
    );
    final DashExecutionResult result = await childInterpreter.executeProgram(
      _parseProgram(source),
    );

    return _CommandSubstitutionResult(
      exitCode: result.exitCode,
      stdoutText: result.stdoutText,
      stderrBytes: result.stderrBytes,
    );
  }

  Future<_InlineInputProcessSubstitutionResult?>
  _maybeExpandInlineInputProcessSubstitution(
    Word target, {
    Map<String, String>? visibleVariables,
  }) async {
    if (target.parts.length != 1) {
      return null;
    }

    final WordPart part = target.parts.single;
    if (part is! ProcessSubstitutionPart ||
        part.kind != ProcessSubstitutionKind.input) {
      return null;
    }

    final DashEnvironment childEnvironment = _forkEnvironment(
      visibleVariables: visibleVariables,
    );
    final DashInterpreter childInterpreter = DashInterpreter(
      childEnvironment,
      loopDepth: 0,
      functionDepth: _functionDepth,
      sourceDepth: _sourceDepth,
      processRegistrar: _processRegistrar,
      sessionState: _sessionState.fork(),
    );
    final DashExecutionResult result = await childInterpreter.executeProgram(
      _parseProgram(part.source),
    );
    return _InlineInputProcessSubstitutionResult(
      stdoutBytes: result.stdoutBytes,
      stderrBytes: result.stderrBytes,
    );
  }

  Future<_ExpandedWord> _expandLocaleTranslation(
    String source, {
    Map<String, String>? visibleVariables,
  }) async {
    final String translated = _translateLocaleString(
      _decodeLocaleTranslationLookupSource(source),
    );
    if (environment.shoptOptionEnabled('noexpand_translation')) {
      return _ExpandedWord(
        value: translated,
        segments: <_ExpandedSegment>[
          _ExpandedSegment(text: translated, quoted: true, splittable: false),
        ],
        processSubstitutions: const <_PreparedProcessSubstitution>[],
        preserveEmpty: true,
        stderrBytes: const <int>[],
        lastCommandSubstitutionExitCode: null,
      );
    }
    return _expandWord(
      DashLexer.parseDoubleQuotedFragment(translated),
      visibleVariables: visibleVariables,
    );
  }

  String _translateLocaleString(String source) {
    final String locale = _effectiveLocaleMessageValue();
    if (_isPosixLocale(locale)) {
      return source;
    }

    final Map<String, String> commandEnvironment = <String, String>{
      ...Platform.environment,
    };
    environment.snapshot().forEach((String name, String value) {
      if (RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(name)) {
        commandEnvironment[name] = value;
      }
    });

    try {
      final ProcessResult result = Process.runSync(
        'gettext',
        <String>[source],
        environment: commandEnvironment,
        runInShell: false,
      );
      if (result.exitCode != 0) {
        return source;
      }
      return result.stdout.toString().replaceFirst(RegExp(r'[\r\n]+$'), '');
    } on ProcessException {
      return source;
    }
  }

  String _effectiveLocaleMessageValue() {
    final String? locale =
        environment['LC_ALL'] ??
        environment['LC_MESSAGES'] ??
        environment['LANG'] ??
        Platform.environment['LC_ALL'] ??
        Platform.environment['LC_MESSAGES'] ??
        Platform.environment['LANG'];
    return locale ?? 'C';
  }

  bool _isPosixLocale(String locale) {
    final String normalized = locale.trim().toUpperCase();
    return normalized.isEmpty ||
        normalized == 'C' ||
        normalized == 'POSIX' ||
        normalized.startsWith('C.') ||
        normalized.startsWith('POSIX.');
  }

  String _decodeLocaleTranslationLookupSource(String source) {
    final StringBuffer buffer = StringBuffer();
    for (int index = 0; index < source.length; index += 1) {
      final String char = source[index];
      if (char != r'\') {
        buffer.write(char);
        continue;
      }

      if (index + 1 >= source.length) {
        buffer.write(char);
        continue;
      }

      final String next = source[index + 1];
      if (next == '\n' || next == '\r') {
        index += 1;
        continue;
      }

      if (next == r'$' || next == '"' || next == r'\') {
        buffer.write(next);
        index += 1;
        continue;
      }

      buffer.write(char);
    }
    return buffer.toString();
  }

  Future<_ExpandedProcessSubstitutionResult> _expandProcessSubstitution(
    String source, {
    required ProcessSubstitutionKind kind,
    Map<String, String>? visibleVariables,
  }) async {
    final DashEnvironment childEnvironment = _forkEnvironment(
      visibleVariables: visibleVariables,
    );
    final Program program = _parseProgram(source);
    final Directory temporaryDirectory = await Directory.systemTemp.createTemp(
      'dash-ps-',
    );
    final String path = _joinPath(
      temporaryDirectory.path,
      kind == ProcessSubstitutionKind.input ? 'input' : 'output',
    );
    final String? fifoError = await _createNamedPipe(path);
    if (fifoError == null) {
      final Future<DashExecutionResult> completion =
          Future<DashExecutionResult>.microtask(() async {
            return kind == ProcessSubstitutionKind.input
                ? _runInputProcessSubstitution(
                    program,
                    environment: childEnvironment,
                    path: path,
                  )
                : _runOutputProcessSubstitution(
                    program,
                    environment: childEnvironment,
                    path: path,
                  );
          });
      return _ExpandedProcessSubstitutionResult(
        path: path,
        processSubstitution: _PreparedProcessSubstitution(
          kind: kind,
          path: path,
          temporaryDirectoryPath: temporaryDirectory.path,
          completion: completion,
          usesNamedPipe: true,
        ),
        stderrBytes: const <int>[],
      );
    }

    final File file = File(path);
    await file.create(recursive: true);

    if (kind == ProcessSubstitutionKind.input) {
      final DashInterpreter childInterpreter = DashInterpreter(
        childEnvironment,
        loopDepth: 0,
        functionDepth: _functionDepth,
        sourceDepth: _sourceDepth,
        processRegistrar: _processRegistrar,
        sessionState: _sessionState.fork(),
      );
      final DashExecutionResult result = await childInterpreter.executeProgram(
        program,
      );
      await file.writeAsBytes(result.stdoutBytes, flush: true);
      return _ExpandedProcessSubstitutionResult(
        path: path,
        processSubstitution: _PreparedProcessSubstitution(
          kind: kind,
          path: path,
          temporaryDirectoryPath: temporaryDirectory.path,
          completion: Future<DashExecutionResult>.value(
            _dropStdoutFromExecutionResult(result),
          ),
          usesNamedPipe: false,
        ),
        stderrBytes: const <int>[],
      );
    }

    return _ExpandedProcessSubstitutionResult(
      path: path,
      processSubstitution: _PreparedProcessSubstitution(
        kind: kind,
        path: path,
        temporaryDirectoryPath: temporaryDirectory.path,
        deferredProgram: program,
        environmentSnapshot: childEnvironment,
        usesNamedPipe: false,
      ),
      stderrBytes: const <int>[],
    );
  }

  Future<DashExecutionResult> _finalizeProcessSubstitutions(
    List<_PreparedProcessSubstitution> substitutions,
  ) async {
    final _OutputAccumulator output = _OutputAccumulator();

    for (final _PreparedProcessSubstitution substitution in substitutions) {
      if (substitution.kind == ProcessSubstitutionKind.input &&
          substitution.usesNamedPipe) {
        unawaited(_completeInputProcessSubstitutionCleanup(substitution));
        continue;
      }

      try {
        if (substitution.completion == null &&
            substitution.deferredProgram == null) {
          continue;
        }

        final DashExecutionResult result;
        if (substitution.completion != null) {
          result = await _awaitProcessSubstitutionResult(substitution);
        } else {
          final List<int> stdinBytes = await File(
            substitution.path,
          ).readAsBytes();
          final DashInterpreter childInterpreter = DashInterpreter(
            substitution.environmentSnapshot!,
            loopDepth: 0,
            functionDepth: _functionDepth,
            sourceDepth: _sourceDepth,
            initialStdinBytes: stdinBytes,
            processRegistrar: _processRegistrar,
            sessionState: _sessionState.fork(),
          );
          result = await childInterpreter.executeProgram(
            substitution.deferredProgram!,
            respectErrexit: false,
          );
        }
        output.addResult(result);
      } catch (error) {
        output.addResult(
          DashExecutionResult(
            exitCode: 0,
            stdoutBytes: const <int>[],
            stderrBytes: utf8.encode(
              'dash: process substitution failed: $error\n',
            ),
          ),
        );
      } finally {
        try {
          await Directory(
            substitution.temporaryDirectoryPath,
          ).delete(recursive: true);
        } catch (_) {}
      }
    }

    return output.build(exitCode: 0);
  }

  Future<void> _cleanupProcessSubstitutions(
    List<_PreparedProcessSubstitution> substitutions,
  ) async {
    for (final _PreparedProcessSubstitution substitution in substitutions) {
      if (substitution.usesNamedPipe) {
        await _unblockProcessSubstitution(substitution);
        await _awaitProcessSubstitutionCompletionBestEffort(substitution);
      }

      try {
        await Directory(
          substitution.temporaryDirectoryPath,
        ).delete(recursive: true);
      } catch (_) {}
    }
  }

  Future<String?> _createNamedPipe(String path) async {
    try {
      final ProcessResult result = await Process.run('mkfifo', <String>[
        path,
      ], runInShell: false);
      if (result.exitCode == 0) {
        return null;
      }

      final String stderr = result.stderr.toString().trim();
      final String stdout = result.stdout.toString().trim();
      return stderr.isNotEmpty
          ? stderr
          : stdout.isNotEmpty
          ? stdout
          : 'mkfifo failed';
    } on ProcessException catch (error) {
      return error.message;
    }
  }

  Future<DashExecutionResult> _runInputProcessSubstitution(
    Program program, {
    required DashEnvironment environment,
    required String path,
  }) async {
    final DashInterpreter childInterpreter = DashInterpreter(
      environment,
      loopDepth: 0,
      functionDepth: _functionDepth,
      sourceDepth: _sourceDepth,
      initialStdoutTargetPath: path,
      processRegistrar: _processRegistrar,
      sessionState: _sessionState.fork(),
    );
    return childInterpreter.executeProgram(program);
  }

  Future<DashExecutionResult> _runOutputProcessSubstitution(
    Program program, {
    required DashEnvironment environment,
    required String path,
  }) async {
    final DashInterpreter childInterpreter = DashInterpreter(
      environment,
      loopDepth: 0,
      functionDepth: _functionDepth,
      sourceDepth: _sourceDepth,
      initialStdinResource: DashFileDescriptorResource.file(
        path: path,
        displayTarget: path,
        readable: true,
        writable: false,
      ),
      processRegistrar: _processRegistrar,
      sessionState: _sessionState.fork(),
    );
    return childInterpreter.executeProgram(program);
  }

  Future<DashExecutionResult> _awaitProcessSubstitutionResult(
    _PreparedProcessSubstitution substitution,
  ) async {
    return substitution.completion!;
  }

  Future<void> _awaitProcessSubstitutionCompletionBestEffort(
    _PreparedProcessSubstitution substitution,
  ) async {
    final Future<DashExecutionResult>? completion = substitution.completion;
    if (completion == null) {
      return;
    }

    try {
      await completion.timeout(const Duration(seconds: 1));
    } catch (_) {}
  }

  Future<void> _completeInputProcessSubstitutionCleanup(
    _PreparedProcessSubstitution substitution,
  ) async {
    await _awaitProcessSubstitutionCompletionBestEffort(substitution);
    try {
      await Directory(
        substitution.temporaryDirectoryPath,
      ).delete(recursive: true);
    } catch (_) {}
  }

  Future<void> _unblockProcessSubstitution(
    _PreparedProcessSubstitution substitution,
  ) async {
    try {
      switch (substitution.kind) {
        case ProcessSubstitutionKind.input:
          await File(substitution.path).openRead().drain<void>();
        case ProcessSubstitutionKind.output:
          final IOSink sink = File(substitution.path).openWrite();
          await sink.close();
      }
    } catch (_) {}
  }

  DashExecutionResult _dropStdoutFromExecutionResult(
    DashExecutionResult result,
  ) {
    final List<_OutputChunk> stderrChunks = result.orderedOutputChunks
        .where(
          (final _OutputChunk chunk) => chunk.channel == _OutputChannel.stderr,
        )
        .toList(growable: false);
    return DashExecutionResult(
      exitCode: result.exitCode,
      stdoutBytes: const <int>[],
      stderrBytes: result.stderrBytes,
      outputChunks: stderrChunks,
      shouldExit: result.shouldExit,
      shouldReturn: result.shouldReturn,
      suppressesErrexit: result.suppressesErrexit,
      loopControl: result.loopControl,
      loopControlLevels: result.loopControlLevels,
    );
  }

  DashEnvironment _forkEnvironment({Map<String, String>? visibleVariables}) {
    return DashEnvironment(
      variables: <String, String>{
        ...environment.snapshot(),
        ...?visibleVariables,
      },
      exportedVariables: environment.exportedVariablesSnapshot(),
      exportedFunctions: environment.exportedFunctionsSnapshot(),
      indexedArrays: environment.indexedArraysSnapshot(),
      associativeArrays: environment.associativeArraysSnapshot(),
      namerefs: environment.namerefsSnapshot(),
      shellOptions: environment.shellOptionsSnapshot(),
      shoptOptions: environment.shoptOptionsSnapshot(),
      traps: environment.trapsSnapshot(),
      workingDirectory: environment.workingDirectory,
      functions: environment.snapshotFunctions(),
      positionalParameters: environment.positionalParametersSnapshot(),
      allocatedFileDescriptors: environment.allocatedFileDescriptorsSnapshot(),
      aliases: environment.aliasesSnapshot(),
      directoryStack: environment.directoryStackSnapshot(),
      commandHashes: environment.commandHashesSnapshot(),
      umaskValue: environment.umaskValue,
      softUlimits: environment.softUlimitsSnapshot(),
      hardUlimits: environment.hardUlimitsSnapshot(),
    );
  }

  Program _parseProgram(String source) {
    return parseDashProgram(
      source,
      aliases: environment.aliasesSnapshot(),
      expandAliases: environment.shoptOptionEnabled('expand_aliases'),
    );
  }

  Future<_ParameterExpansionResult> _expandParameterPart(
    String body, {
    required bool quoted,
    Map<String, String>? visibleVariables,
  }) async {
    final _ParsedParameterExpansion expansion = _parseParameterExpansion(body);
    final BytesBuilder stderrBuilder = BytesBuilder(copy: false);
    final List<_PreparedProcessSubstitution> processSubstitutions =
        <_PreparedProcessSubstitution>[];
    int? lastCommandSubstitutionExitCode;
    final _NormalizedParameterName normalizedName =
        await _normalizeParameterName(
          expansion.name,
          visibleVariables: visibleVariables,
        );
    stderrBuilder.add(normalizedName.stderrBytes);
    processSubstitutions.addAll(normalizedName.processSubstitutions);
    lastCommandSubstitutionExitCode =
        normalizedName.lastCommandSubstitutionExitCode;
    final String parameterName = normalizedName.name;
    final _ResolvedParameterValue resolved = _resolveParameterValue(
      parameterName,
      visibleVariables: visibleVariables,
    );

    bool shouldTreatAsUnset() =>
        !resolved.isSet ||
        (expansion.treatNullAsUnset && resolved.value.isEmpty);

    Future<_ExpandedWord> expandOperandWord() async {
      if (expansion.operandSource == null) {
        return const _ExpandedWord(
          value: '',
          segments: <_ExpandedSegment>[],
          processSubstitutions: <_PreparedProcessSubstitution>[],
          preserveEmpty: false,
          stderrBytes: <int>[],
          lastCommandSubstitutionExitCode: null,
        );
      }

      final _ExpandedWord operand = await _expandWord(
        DashLexer.parseFragment(expansion.operandSource!),
        visibleVariables: visibleVariables,
      );
      stderrBuilder.add(operand.stderrBytes);
      lastCommandSubstitutionExitCode = operand.mergeInto(
        lastCommandSubstitutionExitCode,
      );
      processSubstitutions.addAll(operand.processSubstitutions);
      return operand;
    }

    Future<String> expandOperand() async {
      return (await expandOperandWord()).value;
    }

    Future<_ExpandedWord> expandSecondaryOperandWord() async {
      if (expansion.secondaryOperandSource == null) {
        return const _ExpandedWord(
          value: '',
          segments: <_ExpandedSegment>[],
          processSubstitutions: <_PreparedProcessSubstitution>[],
          preserveEmpty: false,
          stderrBytes: <int>[],
          lastCommandSubstitutionExitCode: null,
        );
      }

      final _ExpandedWord operand = await _expandWord(
        DashLexer.parseFragment(expansion.secondaryOperandSource!),
        visibleVariables: visibleVariables,
      );
      stderrBuilder.add(operand.stderrBytes);
      lastCommandSubstitutionExitCode = operand.mergeInto(
        lastCommandSubstitutionExitCode,
      );
      processSubstitutions.addAll(operand.processSubstitutions);
      return operand;
    }

    _ParameterExpansionResult buildResult({
      required String value,
      List<_ExpandedField>? argumentFields,
    }) {
      return _ParameterExpansionResult(
        value: value,
        argumentFields: argumentFields,
        processSubstitutions: processSubstitutions,
        stderrBytes: stderrBuilder.takeBytes(),
        lastCommandSubstitutionExitCode: lastCommandSubstitutionExitCode,
      );
    }

    switch (expansion.operator) {
      case _ParameterExpansionOperator.simple:
        final _ArrayExpansionResult? arrayExpansion =
            _arrayExpansionForParameter(parameterName, quoted: quoted);
        if (arrayExpansion != null) {
          return buildResult(
            value: arrayExpansion.scalarValue,
            argumentFields: arrayExpansion.argumentFields,
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(value: resolved.value);
      case _ParameterExpansionOperator.length:
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(
          value: '${_parameterLength(parameterName, resolved.value)}',
        );
      case _ParameterExpansionOperator.indices:
        final _ArrayExpansionResult? arrayExpansion =
            _arrayIndicesExpansionForParameter(parameterName, quoted: quoted);
        if (arrayExpansion == null) {
          throw DashRuntimeException('$parameterName: parameter not set');
        }
        return buildResult(
          value: arrayExpansion.scalarValue,
          argumentFields: arrayExpansion.argumentFields,
        );
      case _ParameterExpansionOperator.prefixNamesStar:
      case _ParameterExpansionOperator.prefixNamesAt:
        final _ArrayExpansionResult prefixExpansion =
            _prefixNamesExpansionForParameter(
              parameterName,
              quoted: quoted,
              separateWhenQuoted:
                  expansion.operator ==
                  _ParameterExpansionOperator.prefixNamesAt,
            );
        return buildResult(
          value: prefixExpansion.scalarValue,
          argumentFields: prefixExpansion.argumentFields,
        );
      case _ParameterExpansionOperator.indirect:
        if (environment.isNameref(parameterName)) {
          return buildResult(
            value: environment.namerefTarget(parameterName) ?? '',
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        final String indirectName = resolved.value;
        if (indirectName.isEmpty) {
          return buildResult(value: '');
        }
        if (!_isParameterName(indirectName)) {
          throw DashRuntimeException(
            '$parameterName: invalid indirect expansion',
          );
        }
        final _ArrayExpansionResult? indirectArrayExpansion =
            _arrayExpansionForParameter(indirectName, quoted: quoted) ??
            _arrayIndicesExpansionForParameter(indirectName, quoted: quoted);
        if (indirectArrayExpansion != null) {
          return buildResult(
            value: indirectArrayExpansion.scalarValue,
            argumentFields: indirectArrayExpansion.argumentFields,
          );
        }
        final _ResolvedParameterValue indirectResolved = _resolveParameterValue(
          indirectName,
          visibleVariables: visibleVariables,
        );
        _throwIfNounsetViolation(indirectName, indirectResolved);
        return buildResult(value: indirectResolved.value);
      case _ParameterExpansionOperator.shellQuote:
      case _ParameterExpansionOperator.decodeEscapes:
      case _ParameterExpansionOperator.promptExpand:
      case _ParameterExpansionOperator.uppercaseOperator:
      case _ParameterExpansionOperator.uppercaseAllOperator:
      case _ParameterExpansionOperator.lowercaseOperator:
        final _ArrayExpansionResult? transformedArray =
            _valueTransformArrayExpansionForParameter(
              parameterName,
              quoted: quoted,
              transform: (String value) => _applyParameterAtOperatorTransform(
                value,
                operator: expansion.operator,
              ),
            );
        if (transformedArray != null) {
          return buildResult(
            value: transformedArray.scalarValue,
            argumentFields: transformedArray.argumentFields,
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(
          value: _applyParameterAtOperatorTransform(
            resolved.value,
            operator: expansion.operator,
          ),
        );
      case _ParameterExpansionOperator.declareTransform:
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(
          value: _describeParameterForAtOperator(parameterName),
        );
      case _ParameterExpansionOperator.attributes:
        return buildResult(value: _parameterAttributeFlags(parameterName));
      case _ParameterExpansionOperator.quotedKeyValue:
        final _ArrayExpansionResult? quotedEntries =
            _quotedKeyValueExpansionForParameter(parameterName, quoted: quoted);
        if (quotedEntries != null) {
          return buildResult(
            value: quotedEntries.scalarValue,
            argumentFields: quotedEntries.argumentFields,
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(value: _shellQuote(resolved.value));
      case _ParameterExpansionOperator.splitKeyValue:
        final _ArrayExpansionResult? splitEntries =
            _splitKeyValueExpansionForParameter(parameterName, quoted: quoted);
        if (splitEntries != null) {
          return buildResult(
            value: splitEntries.scalarValue,
            argumentFields: splitEntries.argumentFields,
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(value: _shellQuote(resolved.value));
      case _ParameterExpansionOperator.defaultValue:
        final String value = shouldTreatAsUnset()
            ? await expandOperand()
            : resolved.value;
        return buildResult(value: value);
      case _ParameterExpansionOperator.assignDefault:
        if (!shouldTreatAsUnset()) {
          return buildResult(value: resolved.value);
        }

        if (!_isAssignableParameter(parameterName)) {
          throw DashRuntimeException(
            'Cannot assign to special parameter "$parameterName"',
          );
        }

        final String assignedValue = await expandOperand();
        if (resolved.fromVisibleVariables && visibleVariables != null) {
          visibleVariables[parameterName] = assignedValue;
        } else {
          environment.setVariable(parameterName, assignedValue);
        }

        return buildResult(value: assignedValue);
      case _ParameterExpansionOperator.alternateValue:
        final String value = shouldTreatAsUnset() ? '' : await expandOperand();
        return buildResult(value: value);
      case _ParameterExpansionOperator.errorIfUnset:
        if (!shouldTreatAsUnset()) {
          return buildResult(value: resolved.value);
        }

        final String message =
            expansion.operandSource == null || expansion.operandSource!.isEmpty
            ? '$parameterName: parameter null or not set'
            : '$parameterName: ${await expandOperand()}';
        throw DashRuntimeException(message);
      case _ParameterExpansionOperator.substring:
        final int offset = expansion.operandSource == null
            ? 0
            : (await _evaluateArithmetic(
                expansion.operandSource!,
                visibleVariables: visibleVariables,
              )).value;
        final int? length = expansion.secondaryOperandSource == null
            ? null
            : (await _evaluateArithmetic(
                expansion.secondaryOperandSource!,
                visibleVariables: visibleVariables,
              )).value;
        final _ArrayExpansionResult? arrayExpansion =
            _substringArrayExpansionForParameter(
              parameterName,
              quoted: quoted,
              offset: offset,
              length: length,
            );
        if (arrayExpansion != null) {
          return buildResult(
            value: arrayExpansion.scalarValue,
            argumentFields: arrayExpansion.argumentFields,
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(
          value: _sliceParameterValue(resolved.value, offset, length),
        );
      case _ParameterExpansionOperator.replaceFirst:
      case _ParameterExpansionOperator.replaceAll:
      case _ParameterExpansionOperator.replacePrefix:
      case _ParameterExpansionOperator.replaceSuffix:
        final _ExpandedWord pattern = await expandOperandWord();
        final _ExpandedWord replacement = await expandSecondaryOperandWord();
        final _ArrayExpansionResult? replacedArray =
            _replacementTransformArrayExpansionForParameter(
              parameterName,
              quoted: quoted,
              pattern: pattern,
              replacement: replacement,
              operator: expansion.operator,
            );
        if (replacedArray != null) {
          return buildResult(
            value: replacedArray.scalarValue,
            argumentFields: replacedArray.argumentFields,
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(
          value: _applyPatternReplacement(
            resolved.value,
            pattern,
            replacement.value,
            expansion.operator,
          ),
        );
      case _ParameterExpansionOperator.removePrefixShortest:
      case _ParameterExpansionOperator.removePrefixLongest:
      case _ParameterExpansionOperator.removeSuffixShortest:
      case _ParameterExpansionOperator.removeSuffixLongest:
        final _ExpandedWord pattern = await expandOperandWord();
        final _ArrayExpansionResult? transformedArray =
            _patternTransformArrayExpansionForParameter(
              parameterName,
              quoted: quoted,
              pattern: pattern,
              operator: expansion.operator,
            );
        if (transformedArray != null) {
          return buildResult(
            value: transformedArray.scalarValue,
            argumentFields: transformedArray.argumentFields,
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(
          value: _applyPatternRemoval(
            resolved.value,
            pattern,
            expansion.operator,
          ),
        );
      case _ParameterExpansionOperator.uppercaseFirst:
      case _ParameterExpansionOperator.uppercaseAll:
      case _ParameterExpansionOperator.lowercaseFirst:
      case _ParameterExpansionOperator.lowercaseAll:
        final _ExpandedWord? pattern = expansion.operandSource == null
            ? null
            : await expandOperandWord();
        final _ArrayExpansionResult? transformedArray =
            _caseTransformArrayExpansionForParameter(
              parameterName,
              quoted: quoted,
              pattern: pattern,
              operator: expansion.operator,
            );
        if (transformedArray != null) {
          return buildResult(
            value: transformedArray.scalarValue,
            argumentFields: transformedArray.argumentFields,
          );
        }
        _throwIfNounsetViolation(parameterName, resolved);
        return buildResult(
          value: _applyCaseConversion(
            resolved.value,
            operator: expansion.operator,
            pattern: pattern,
          ),
        );
    }
  }

  _ParsedParameterExpansion _parseParameterExpansion(String body) {
    if (body.isEmpty) {
      throw const DashSyntaxException('Empty parameter expansion');
    }

    if (body.startsWith('!')) {
      final String candidate = body.substring(1);
      final _VariableReference? reference = _parseVariableReference(candidate);
      if (reference != null &&
          (reference.subscript == '@' || reference.subscript == '*')) {
        return _ParsedParameterExpansion(
          name: candidate,
          operator: _ParameterExpansionOperator.indices,
          treatNullAsUnset: false,
        );
      }
      if (candidate.endsWith('*') || candidate.endsWith('@')) {
        final String prefix = candidate.substring(0, candidate.length - 1);
        if (_isAssignableParameter(prefix)) {
          return _ParsedParameterExpansion(
            name: prefix,
            operator: candidate.endsWith('*')
                ? _ParameterExpansionOperator.prefixNamesStar
                : _ParameterExpansionOperator.prefixNamesAt,
            treatNullAsUnset: false,
          );
        }
      }
      if (_isParameterName(candidate)) {
        return _ParsedParameterExpansion(
          name: candidate,
          operator: _ParameterExpansionOperator.indirect,
          treatNullAsUnset: false,
        );
      }
    }

    if (body.startsWith('#')) {
      final String candidate = body.substring(1);
      if (_isParameterName(candidate)) {
        return _ParsedParameterExpansion(
          name: candidate,
          operator: _ParameterExpansionOperator.length,
          treatNullAsUnset: false,
        );
      }
    }

    final String name = _parseParameterName(body);
    final String rest = body.substring(name.length);
    if (rest.isEmpty) {
      return _ParsedParameterExpansion(
        name: name,
        operator: _ParameterExpansionOperator.simple,
        treatNullAsUnset: false,
      );
    }

    final _ParsedParameterExpansion? substringExpansion =
        _tryParseSubstringExpansion(name, rest);
    if (substringExpansion != null) {
      return substringExpansion;
    }

    final _ParsedParameterExpansion? replacementExpansion =
        _tryParseReplacementExpansion(name, rest);
    if (replacementExpansion != null) {
      return replacementExpansion;
    }

    final _ParsedParameterExpansion? caseConversionExpansion =
        _tryParseCaseConversionExpansion(name, rest);
    if (caseConversionExpansion != null) {
      return caseConversionExpansion;
    }

    final _ParsedParameterExpansion? atOperatorExpansion =
        _tryParseAtOperatorExpansion(name, rest);
    if (atOperatorExpansion != null) {
      return atOperatorExpansion;
    }

    for (final (_ParameterExpansionOperator operator, String lexeme)
        in const <(_ParameterExpansionOperator, String)>[
          (_ParameterExpansionOperator.removePrefixLongest, '##'),
          (_ParameterExpansionOperator.removePrefixShortest, '#'),
          (_ParameterExpansionOperator.removeSuffixLongest, '%%'),
          (_ParameterExpansionOperator.removeSuffixShortest, '%'),
        ]) {
      if (rest.startsWith(lexeme)) {
        return _ParsedParameterExpansion(
          name: name,
          operator: operator,
          treatNullAsUnset: false,
          operandSource: rest.substring(lexeme.length),
        );
      }
    }

    for (final (_ParameterExpansionOperator operator, String lexeme, bool colon)
        in const <(_ParameterExpansionOperator, String, bool)>[
          (_ParameterExpansionOperator.defaultValue, ':-', true),
          (_ParameterExpansionOperator.assignDefault, ':=', true),
          (_ParameterExpansionOperator.alternateValue, ':+', true),
          (_ParameterExpansionOperator.errorIfUnset, ':?', true),
          (_ParameterExpansionOperator.defaultValue, '-', false),
          (_ParameterExpansionOperator.assignDefault, '=', false),
          (_ParameterExpansionOperator.alternateValue, '+', false),
          (_ParameterExpansionOperator.errorIfUnset, '?', false),
        ]) {
      if (rest.startsWith(lexeme)) {
        return _ParsedParameterExpansion(
          name: name,
          operator: operator,
          treatNullAsUnset: colon,
          operandSource: rest.substring(lexeme.length),
        );
      }
    }

    throw DashSyntaxException('Unsupported parameter expansion "{$body}"');
  }

  _ParsedParameterExpansion? _tryParseReplacementExpansion(
    String name,
    String rest,
  ) {
    if (!rest.startsWith('/')) {
      return null;
    }

    _ParameterExpansionOperator operator =
        _ParameterExpansionOperator.replaceFirst;
    int start = 1;
    if (rest.length >= 2 && rest[1] == '/') {
      operator = _ParameterExpansionOperator.replaceAll;
      start = 2;
    } else if (rest.length >= 2 && rest[1] == '#') {
      operator = _ParameterExpansionOperator.replacePrefix;
      start = 2;
    } else if (rest.length >= 2 && rest[1] == '%') {
      operator = _ParameterExpansionOperator.replaceSuffix;
      start = 2;
    }

    final String expression = rest.substring(start);
    final int separator = _findTopLevelParameterSeparator(expression, '/');
    if (separator == -1) {
      return _ParsedParameterExpansion(
        name: name,
        operator: operator,
        treatNullAsUnset: false,
        operandSource: expression,
        secondaryOperandSource: '',
      );
    }

    return _ParsedParameterExpansion(
      name: name,
      operator: operator,
      treatNullAsUnset: false,
      operandSource: expression.substring(0, separator),
      secondaryOperandSource: expression.substring(separator + 1),
    );
  }

  _ParsedParameterExpansion? _tryParseCaseConversionExpansion(
    String name,
    String rest,
  ) {
    for (final (_ParameterExpansionOperator operator, String lexeme)
        in const <(_ParameterExpansionOperator, String)>[
          (_ParameterExpansionOperator.uppercaseAll, '^^'),
          (_ParameterExpansionOperator.uppercaseFirst, '^'),
          (_ParameterExpansionOperator.lowercaseAll, ',,'),
          (_ParameterExpansionOperator.lowercaseFirst, ','),
        ]) {
      if (!rest.startsWith(lexeme)) {
        continue;
      }

      return _ParsedParameterExpansion(
        name: name,
        operator: operator,
        treatNullAsUnset: false,
        operandSource: rest.substring(lexeme.length),
      );
    }

    return null;
  }

  _ParsedParameterExpansion? _tryParseAtOperatorExpansion(
    String name,
    String rest,
  ) {
    if (rest.length != 2 || !rest.startsWith('@')) {
      return null;
    }

    final _ParameterExpansionOperator? operator = switch (rest[1]) {
      'Q' => _ParameterExpansionOperator.shellQuote,
      'E' => _ParameterExpansionOperator.decodeEscapes,
      'P' => _ParameterExpansionOperator.promptExpand,
      'A' => _ParameterExpansionOperator.declareTransform,
      'a' => _ParameterExpansionOperator.attributes,
      'K' => _ParameterExpansionOperator.quotedKeyValue,
      'k' => _ParameterExpansionOperator.splitKeyValue,
      'U' => _ParameterExpansionOperator.uppercaseAllOperator,
      'u' => _ParameterExpansionOperator.uppercaseOperator,
      'L' => _ParameterExpansionOperator.lowercaseOperator,
      _ => null,
    };
    if (operator == null) {
      return null;
    }

    return _ParsedParameterExpansion(
      name: name,
      operator: operator,
      treatNullAsUnset: false,
    );
  }

  _ParsedParameterExpansion? _tryParseSubstringExpansion(
    String name,
    String rest,
  ) {
    if (!rest.startsWith(':')) {
      return null;
    }

    if (rest.length >= 2) {
      final String next = rest[1];
      if (next == '-' || next == '=' || next == '+' || next == '?') {
        return null;
      }
    }

    final String expression = rest.substring(1);
    final int separator = _findTopLevelParameterSeparator(expression, ':');
    if (separator == -1) {
      return _ParsedParameterExpansion(
        name: name,
        operator: _ParameterExpansionOperator.substring,
        treatNullAsUnset: false,
        operandSource: expression.trim(),
      );
    }

    return _ParsedParameterExpansion(
      name: name,
      operator: _ParameterExpansionOperator.substring,
      treatNullAsUnset: false,
      operandSource: expression.substring(0, separator).trim(),
      secondaryOperandSource: expression.substring(separator + 1).trim(),
    );
  }

  int _findTopLevelParameterSeparator(String source, String separator) {
    int parenDepth = 0;
    int bracketDepth = 0;
    bool inSingleQuotes = false;
    bool inDoubleQuotes = false;
    bool escaped = false;

    for (int index = 0; index < source.length; index += 1) {
      final String char = source[index];

      if (escaped) {
        escaped = false;
        continue;
      }

      if (inSingleQuotes) {
        if (char == "'") {
          inSingleQuotes = false;
        }
        continue;
      }

      if (inDoubleQuotes) {
        if (char == r'\') {
          escaped = true;
          continue;
        }
        if (char == '"') {
          inDoubleQuotes = false;
        }
        continue;
      }

      if (char == r'\') {
        escaped = true;
        continue;
      }

      if (char == "'") {
        inSingleQuotes = true;
        continue;
      }

      if (char == '"') {
        inDoubleQuotes = true;
        continue;
      }

      if (char == '(') {
        parenDepth += 1;
        continue;
      }

      if (char == ')' && parenDepth > 0) {
        parenDepth -= 1;
        continue;
      }

      if (char == '[') {
        bracketDepth += 1;
        continue;
      }

      if (char == ']' && bracketDepth > 0) {
        bracketDepth -= 1;
        continue;
      }

      if (char == separator && parenDepth == 0 && bracketDepth == 0) {
        return index;
      }
    }

    return -1;
  }

  _ResolvedParameterValue _resolveParameterValue(
    String name, {
    Map<String, String>? visibleVariables,
  }) {
    name = _normalizeConcreteVariableReference(name);
    if (visibleVariables != null && visibleVariables.containsKey(name)) {
      return _ResolvedParameterValue(
        value: visibleVariables[name]!,
        isSet: true,
        fromVisibleVariables: true,
      );
    }

    final Map<String, String> variables = environment.snapshot();
    final List<String> positionalParameters = environment
        .positionalParametersSnapshot();

    if (name == '?' || name == '#' || name == '@' || name == '*') {
      return _ResolvedParameterValue(
        value: environment[name] ?? '',
        isSet: true,
        fromVisibleVariables: false,
      );
    }

    final int? index = int.tryParse(name);
    if (index != null) {
      if (index == 0) {
        return _ResolvedParameterValue(
          value: variables['0'] ?? '',
          isSet: variables.containsKey('0'),
          fromVisibleVariables: false,
        );
      }

      final bool isSet = index <= positionalParameters.length;
      return _ResolvedParameterValue(
        value: isSet ? positionalParameters[index - 1] : '',
        isSet: isSet,
        fromVisibleVariables: false,
      );
    }

    final _VariableReference? variableReference = _parseVariableReference(name);
    if (variableReference != null && variableReference.subscript != null) {
      final List<String>? arrayValues =
          variableReference.subscript == '@' ||
              variableReference.subscript == '*'
          ? _arrayLikeParameterValues(
              variableReference,
              includeEmptyArrays: true,
            )
          : null;
      final String? value =
          variableReference.subscript == '@' ||
              variableReference.subscript == '*'
          ? _joinArrayExpansionValues(arrayValues ?? const <String>[])
          : environment[name];
      final bool isSet =
          variableReference.subscript == '@' ||
              variableReference.subscript == '*'
          ? environment.hasIndexedArrayEntries(variableReference.name) ||
                _scalarLikeArrayParameterIsSet(variableReference)
          : environment.hasIndexedArrayElement(
              variableReference.name,
              variableReference.subscript!,
            );
      return _ResolvedParameterValue(
        value: value ?? '',
        isSet: isSet,
        fromVisibleVariables: false,
      );
    }

    return _ResolvedParameterValue(
      value: environment[name] ?? '',
      isSet:
          variables.containsKey(name) ||
          environment.isNameref(name) ||
          environment.hasIndexedArrayElement(name, '0'),
      fromVisibleVariables: false,
    );
  }

  _VariableReference? _arrayLikeParameterReference(String name) {
    final _VariableReference? reference = _parseVariableReference(name);
    if (reference == null ||
        (reference.subscript != '@' && reference.subscript != '*')) {
      return null;
    }
    return reference;
  }

  bool _scalarLikeArrayParameterIsSet(_VariableReference reference) {
    return !environment.hasIndexedArray(reference.name) &&
        environment.containsVariable(reference.name);
  }

  List<String>? _arrayLikeParameterValues(
    _VariableReference reference, {
    required bool includeEmptyArrays,
  }) {
    if (environment.hasIndexedArray(reference.name)) {
      final List<String> values = environment.indexedArrayValues(
        reference.name,
      );
      if (values.isEmpty && !includeEmptyArrays) {
        return null;
      }
      return values;
    }

    if (_scalarLikeArrayParameterIsSet(reference)) {
      return <String>[environment[reference.name] ?? ''];
    }

    return includeEmptyArrays ? const <String>[] : null;
  }

  List<String>? _arrayLikeParameterKeys(
    _VariableReference reference, {
    required bool includeEmptyArrays,
  }) {
    if (environment.hasIndexedArray(reference.name)) {
      final List<String> keys = environment.indexedArrayKeys(reference.name);
      if (keys.isEmpty && !includeEmptyArrays) {
        return null;
      }
      return keys;
    }

    if (_scalarLikeArrayParameterIsSet(reference)) {
      return const <String>['0'];
    }

    return includeEmptyArrays ? const <String>[] : null;
  }

  _ArrayExpansionResult _emptyArrayLikeExpansion(
    _VariableReference reference, {
    required bool quoted,
  }) {
    return _buildArrayExpansionResult(
      const <String>[],
      quoted: quoted,
      joinIntoSingleField: quoted && reference.subscript == '*',
    );
  }

  _ArrayExpansionResult? _arrayExpansionForParameter(
    String name, {
    required bool quoted,
  }) {
    final _VariableReference? reference = _arrayLikeParameterReference(name);
    if (reference == null) {
      return null;
    }

    final List<String>? values = _arrayLikeParameterValues(
      reference,
      includeEmptyArrays: false,
    );
    if (values == null) {
      return null;
    }
    return _buildArrayExpansionResult(
      values,
      quoted: quoted,
      joinIntoSingleField: quoted && reference.subscript == '*',
    );
  }

  _ArrayExpansionResult? _arrayIndicesExpansionForParameter(
    String name, {
    required bool quoted,
  }) {
    final _VariableReference? reference = _arrayLikeParameterReference(name);
    if (reference == null) {
      return null;
    }

    final List<String>? values = _arrayLikeParameterKeys(
      reference,
      includeEmptyArrays: true,
    );
    if (values == null) {
      return _emptyArrayLikeExpansion(reference, quoted: quoted);
    }
    return _buildArrayExpansionResult(
      values,
      quoted: quoted,
      joinIntoSingleField: quoted && reference.subscript == '*',
    );
  }

  _ArrayExpansionResult? _substringArrayExpansionForParameter(
    String name, {
    required bool quoted,
    required int offset,
    required int? length,
  }) {
    final _VariableReference? reference = _arrayLikeParameterReference(name);
    if (reference == null) {
      return null;
    }

    if (_scalarLikeArrayParameterIsSet(reference)) {
      final String value = environment[reference.name] ?? '';
      return _buildArrayExpansionResult(
        <String>[_sliceParameterValue(value, offset, length)],
        quoted: quoted,
        joinIntoSingleField: quoted && reference.subscript == '*',
      );
    }

    final List<String>? values = _arrayLikeParameterValues(
      reference,
      includeEmptyArrays: true,
    );
    if (values == null) {
      return _emptyArrayLikeExpansion(reference, quoted: quoted);
    }
    final List<String> sliced = _sliceArrayValues(values, offset, length);
    return _buildArrayExpansionResult(
      sliced,
      quoted: quoted,
      joinIntoSingleField: quoted && reference.subscript == '*',
    );
  }

  _ArrayExpansionResult? _patternTransformArrayExpansionForParameter(
    String name, {
    required bool quoted,
    required _ExpandedWord pattern,
    required _ParameterExpansionOperator operator,
  }) {
    final _VariableReference? reference = _arrayLikeParameterReference(name);
    if (reference == null) {
      return null;
    }

    final List<String>? values = _arrayLikeParameterValues(
      reference,
      includeEmptyArrays: true,
    );
    if (values == null) {
      return _emptyArrayLikeExpansion(reference, quoted: quoted);
    }

    final List<String> transformed = values
        .map((String value) => _applyPatternRemoval(value, pattern, operator))
        .toList(growable: false);
    return _buildArrayExpansionResult(
      transformed,
      quoted: quoted,
      joinIntoSingleField: quoted && reference.subscript == '*',
    );
  }

  _ArrayExpansionResult? _replacementTransformArrayExpansionForParameter(
    String name, {
    required bool quoted,
    required _ExpandedWord pattern,
    required _ExpandedWord replacement,
    required _ParameterExpansionOperator operator,
  }) {
    final _VariableReference? reference = _arrayLikeParameterReference(name);
    if (reference == null) {
      return null;
    }

    final List<String>? values = _arrayLikeParameterValues(
      reference,
      includeEmptyArrays: true,
    );
    if (values == null) {
      return _emptyArrayLikeExpansion(reference, quoted: quoted);
    }

    final List<String> transformed = values
        .map(
          (String value) => _applyPatternReplacement(
            value,
            pattern,
            replacement.value,
            operator,
          ),
        )
        .toList(growable: false);
    return _buildArrayExpansionResult(
      transformed,
      quoted: quoted,
      joinIntoSingleField: quoted && reference.subscript == '*',
    );
  }

  _ArrayExpansionResult? _caseTransformArrayExpansionForParameter(
    String name, {
    required bool quoted,
    required _ExpandedWord? pattern,
    required _ParameterExpansionOperator operator,
  }) {
    final _VariableReference? reference = _arrayLikeParameterReference(name);
    if (reference == null) {
      return null;
    }

    final List<String>? values = _arrayLikeParameterValues(
      reference,
      includeEmptyArrays: true,
    );
    if (values == null) {
      return _emptyArrayLikeExpansion(reference, quoted: quoted);
    }

    final List<String> transformed = values
        .map(
          (String value) =>
              _applyCaseConversion(value, operator: operator, pattern: pattern),
        )
        .toList(growable: false);
    return _buildArrayExpansionResult(
      transformed,
      quoted: quoted,
      joinIntoSingleField: quoted && reference.subscript == '*',
    );
  }

  _ArrayExpansionResult? _valueTransformArrayExpansionForParameter(
    String name, {
    required bool quoted,
    required String Function(String value) transform,
  }) {
    final _VariableReference? reference = _arrayLikeParameterReference(name);
    if (reference == null) {
      return null;
    }

    final List<String>? values = _arrayLikeParameterValues(
      reference,
      includeEmptyArrays: true,
    );
    if (values == null) {
      return _emptyArrayLikeExpansion(reference, quoted: quoted);
    }

    final List<String> transformed = values
        .map(transform)
        .toList(growable: false);
    return _buildArrayExpansionResult(
      transformed,
      quoted: quoted,
      joinIntoSingleField: quoted && reference.subscript == '*',
    );
  }

  _ArrayExpansionResult _prefixNamesExpansionForParameter(
    String prefix, {
    required bool quoted,
    required bool separateWhenQuoted,
  }) {
    final Set<String> names = <String>{
      ...environment.snapshot().keys,
      ...environment.indexedArraysSnapshot().keys,
      ...environment.namerefsSnapshot().keys,
    }.where((String name) => name.startsWith(prefix)).toSet();
    final List<String> values = names.toList()..sort();
    return _buildArrayExpansionResult(
      values,
      quoted: quoted,
      joinIntoSingleField: quoted && !separateWhenQuoted,
    );
  }

  _ArrayExpansionResult? _quotedKeyValueExpansionForParameter(
    String name, {
    required bool quoted,
  }) {
    final Map<String, String>? entries = _parameterEntriesForKeyValue(name);
    if (entries == null) {
      return null;
    }

    final List<String> values = entries.entries
        .map(
          (MapEntry<String, String> entry) =>
              '[${_shellQuote(entry.key)}]=${_shellQuote(entry.value)}',
        )
        .toList(growable: false);
    return _buildArrayExpansionResult(
      values,
      quoted: quoted,
      joinIntoSingleField: quoted,
    );
  }

  _ArrayExpansionResult? _splitKeyValueExpansionForParameter(
    String name, {
    required bool quoted,
  }) {
    final Map<String, String>? entries = _parameterEntriesForKeyValue(name);
    if (entries == null) {
      return null;
    }

    final List<_ExpandedField> fields = <_ExpandedField>[];
    final List<String> scalarPieces = <String>[];
    for (final MapEntry<String, String> entry in entries.entries) {
      fields.add(
        _singleExpandedField(entry.key, quoted: true, preserveEmpty: true),
      );
      fields.add(
        _singleExpandedField(entry.value, quoted: true, preserveEmpty: true),
      );
      scalarPieces.add(entry.key);
      scalarPieces.add(entry.value);
    }

    return _ArrayExpansionResult(
      scalarValue: scalarPieces.join(_arrayJoinSeparator()),
      argumentFields: fields,
    );
  }

  Map<String, String>? _parameterEntriesForKeyValue(String name) {
    if (name == '@' || name == '*') {
      final List<String> positional = environment
          .positionalParametersSnapshot();
      return <String, String>{
        for (int index = 0; index < positional.length; index += 1)
          '$index': positional[index],
      };
    }

    final _VariableReference? reference = _parseVariableReference(name);
    if (reference != null &&
        (reference.subscript == '@' || reference.subscript == '*')) {
      if (environment.hasIndexedArray(reference.name)) {
        final Map<String, String> values = environment
            .indexedArraysSnapshot()[reference.name]!;
        final List<String> orderedKeys = environment.indexedArrayKeys(
          reference.name,
        );
        return <String, String>{
          for (final String key in orderedKeys) key: values[key] ?? '',
        };
      }

      if (environment.containsVariable(reference.name)) {
        return <String, String>{'0': environment[reference.name] ?? ''};
      }

      return <String, String>{};
    }

    if (environment.hasIndexedArray(name)) {
      final Map<String, String> values = environment
          .indexedArraysSnapshot()[name]!;
      final List<String> orderedKeys = environment.indexedArrayKeys(name);
      return <String, String>{
        for (final String key in orderedKeys) key: values[key] ?? '',
      };
    }

    return null;
  }

  String _applyParameterAtOperatorTransform(
    String value, {
    required _ParameterExpansionOperator operator,
  }) {
    return switch (operator) {
      _ParameterExpansionOperator.shellQuote => _shellQuote(value),
      _ParameterExpansionOperator.decodeEscapes => _decodeAnsiCEscapes(value),
      _ParameterExpansionOperator.promptExpand => _expandPromptString(value),
      _ParameterExpansionOperator.uppercaseOperator =>
        value.isEmpty
            ? value
            : '${value[0].toUpperCase()}${value.substring(1)}',
      _ParameterExpansionOperator.uppercaseAllOperator => value.toUpperCase(),
      _ParameterExpansionOperator.lowercaseOperator => value.toLowerCase(),
      _ => value,
    };
  }

  String _describeParameterForAtOperator(String name) {
    final _VariableReference? reference = _parseVariableReference(name);
    if (reference != null && reference.subscript != null) {
      final String elementName = '${reference.name}[${reference.subscript}]';
      return 'declare -- $elementName=${_shellQuote(environment[name] ?? '')}';
    }

    if (environment.isNameref(name)) {
      return 'declare -n $name=${environment.namerefTarget(name) ?? ''}';
    }

    if (environment.hasIndexedArray(name)) {
      final String flag = environment.isAssociativeArray(name) ? '-A' : '-a';
      final List<String> keys = environment.indexedArrayKeys(name);
      if (keys.isEmpty) {
        return 'declare $flag $name';
      }

      final Map<String, String> values = environment
          .indexedArraysSnapshot()[name]!;
      final String initializer = keys
          .map((String key) => '[$key]=${_shellQuote(values[key] ?? '')}')
          .join(' ');
      return 'declare $flag $name=($initializer)';
    }

    if (environment.containsVariable(name)) {
      final String value = environment[name] ?? '';
      final String exportFlag = environment.isExported(name) ? ' -x' : '';
      return 'declare$exportFlag -- $name=${_shellQuote(value)}';
    }

    return 'declare -- $name';
  }

  String _parameterAttributeFlags(String name) {
    final StringBuffer buffer = StringBuffer();
    final _VariableReference? reference = _parseVariableReference(name);
    final String baseName = reference?.name ?? name;

    if (environment.isNameref(baseName)) {
      buffer.write('n');
    }
    if (environment.isAssociativeArray(baseName)) {
      buffer.write('A');
    } else if (environment.hasIndexedArray(baseName)) {
      buffer.write('a');
    }
    if (environment.isExported(baseName)) {
      buffer.write('x');
    }
    return buffer.toString();
  }

  String _expandPromptString(String value) {
    final String user =
        environment['USER'] ?? Platform.environment['USER'] ?? '';
    final String hostname = Platform.localHostname;
    final String cwd = environment['PWD'] ?? environment.workingDirectory.path;
    final String home = environment['HOME'] ?? '';
    final String displayCwd = home.isNotEmpty && cwd.startsWith(home)
        ? '~${cwd.substring(home.length)}'
        : cwd;
    final String baseCwd = _basename(cwd);
    final String promptChar = _currentEffectiveUserId() == 0 ? '#' : r'$';
    final StringBuffer buffer = StringBuffer();

    for (int index = 0; index < value.length; index += 1) {
      final String char = value[index];
      if (char != r'\' || index + 1 >= value.length) {
        buffer.write(char);
        continue;
      }

      index += 1;
      switch (value[index]) {
        case 'a':
          buffer.write('\x07');
          break;
        case 'e':
          buffer.write('\x1B');
          break;
        case 'h':
          buffer.write(hostname.split('.').first);
          break;
        case 'H':
          buffer.write(hostname);
          break;
        case 'n':
          buffer.write('\n');
          break;
        case 'r':
          buffer.write('\r');
          break;
        case 'u':
          buffer.write(user);
          break;
        case 'w':
          buffer.write(displayCwd);
          break;
        case 'W':
          buffer.write(baseCwd.isEmpty ? cwd : baseCwd);
          break;
        case r'$':
          buffer.write(promptChar);
          break;
        case r'\':
          buffer.write(r'\');
          break;
        default:
          buffer.write(value[index]);
          break;
      }
    }

    return buffer.toString();
  }

  String _decodeAnsiCEscapes(String value) {
    bool isOctalDigit(String char) =>
        char.codeUnitAt(0) >= 48 && char.codeUnitAt(0) <= 55;
    bool isHexDigit(String char) =>
        (char.codeUnitAt(0) >= 48 && char.codeUnitAt(0) <= 57) ||
        (char.codeUnitAt(0) >= 65 && char.codeUnitAt(0) <= 70) ||
        (char.codeUnitAt(0) >= 97 && char.codeUnitAt(0) <= 102);
    String decodeCodePointOrLiteral(
      String escape,
      String digits, {
      required int radix,
    }) {
      try {
        final int codePoint = int.parse(digits, radix: radix);
        return String.fromCharCode(codePoint);
      } on FormatException {
        return '\\$escape$digits';
      } on RangeError {
        return '\\$escape$digits';
      }
    }

    final StringBuffer buffer = StringBuffer();
    for (int index = 0; index < value.length; index += 1) {
      final String char = value[index];
      if (char != r'\') {
        buffer.write(char);
        continue;
      }

      if (index + 1 >= value.length) {
        buffer.write(r'\');
        break;
      }

      final String next = value[index + 1];
      switch (next) {
        case 'a':
          buffer.write('\x07');
          index += 1;
          break;
        case 'b':
          buffer.write('\b');
          index += 1;
          break;
        case 'e':
        case 'E':
          buffer.write('\x1B');
          index += 1;
          break;
        case 'f':
          buffer.write('\f');
          index += 1;
          break;
        case 'n':
          buffer.write('\n');
          index += 1;
          break;
        case 'r':
          buffer.write('\r');
          index += 1;
          break;
        case 't':
          buffer.write('\t');
          index += 1;
          break;
        case 'v':
          buffer.write('\x0B');
          index += 1;
          break;
        case r'\':
        case "'":
        case '"':
        case '?':
          buffer.write(next);
          index += 1;
          break;
        case 'c':
          if (index + 2 >= value.length) {
            index += 1;
            break;
          }
          final String control = value[index + 2];
          buffer.write(
            control == '?'
                ? String.fromCharCode(0x7F)
                : String.fromCharCode(
                    control.toUpperCase().codeUnitAt(0) & 0x1F,
                  ),
          );
          index += 2;
          break;
        case 'x':
          int end = index + 2;
          while (end < value.length &&
              end < index + 4 &&
              isHexDigit(value[end])) {
            end += 1;
          }
          if (end == index + 2) {
            buffer.write(r'\x');
            index += 1;
            break;
          }
          buffer.write(
            decodeCodePointOrLiteral(
              next,
              value.substring(index + 2, end),
              radix: 16,
            ),
          );
          index = end - 1;
          break;
        case 'u':
        case 'U':
          final int maxDigits = next == 'u' ? 4 : 8;
          int end = index + 2;
          while (end < value.length &&
              end < index + 2 + maxDigits &&
              isHexDigit(value[end])) {
            end += 1;
          }
          if (end == index + 2) {
            buffer.write('\\$next');
            index += 1;
            break;
          }
          buffer.write(
            decodeCodePointOrLiteral(
              next,
              value.substring(index + 2, end),
              radix: 16,
            ),
          );
          index = end - 1;
          break;
        default:
          if (isOctalDigit(next)) {
            int end = index + 2;
            while (end < value.length &&
                end < index + 4 &&
                isOctalDigit(value[end])) {
              end += 1;
            }
            buffer.write(
              String.fromCharCode(
                int.parse(value.substring(index + 1, end), radix: 8),
              ),
            );
            index = end - 1;
            break;
          }
          buffer.write('\\$next');
          index += 1;
          break;
      }
    }

    return buffer.toString();
  }

  List<String> _sliceArrayValues(List<String> values, int offset, int? length) {
    if (values.isEmpty) {
      return const <String>[];
    }

    int start = offset < 0 ? values.length + offset : offset;
    if (start < 0) {
      start = 0;
    } else if (start > values.length) {
      start = values.length;
    }

    int end = values.length;
    if (length != null) {
      end = length < 0 ? values.length + length : start + length;
    }
    if (end < start) {
      end = start;
    } else if (end > values.length) {
      end = values.length;
    }

    return values.sublist(start, end);
  }

  String _sliceParameterValue(String value, int offset, int? length) {
    final List<int> runes = value.runes.toList(growable: false);
    int start = offset < 0 ? runes.length + offset : offset;
    if (start < 0) {
      start = 0;
    } else if (start > runes.length) {
      start = runes.length;
    }

    int end = runes.length;
    if (length != null) {
      end = length < 0 ? runes.length + length : start + length;
    }
    if (end < start) {
      end = start;
    } else if (end > runes.length) {
      end = runes.length;
    }

    return String.fromCharCodes(runes.sublist(start, end));
  }

  String _applyPatternRemoval(
    String value,
    _ExpandedWord pattern,
    _ParameterExpansionOperator operator,
  ) {
    final RegExp matcher = _compileShellPattern(
      _buildPatternText(pattern.segments),
      pathMode: false,
    );
    switch (operator) {
      case _ParameterExpansionOperator.removePrefixShortest:
        for (int end = 0; end <= value.length; end += 1) {
          if (matcher.hasMatch(value.substring(0, end))) {
            return value.substring(end);
          }
        }
        return value;
      case _ParameterExpansionOperator.removePrefixLongest:
        for (int end = value.length; end >= 0; end -= 1) {
          if (matcher.hasMatch(value.substring(0, end))) {
            return value.substring(end);
          }
        }
        return value;
      case _ParameterExpansionOperator.removeSuffixShortest:
        for (int start = value.length; start >= 0; start -= 1) {
          if (matcher.hasMatch(value.substring(start))) {
            return value.substring(0, start);
          }
        }
        return value;
      case _ParameterExpansionOperator.removeSuffixLongest:
        for (int start = 0; start <= value.length; start += 1) {
          if (matcher.hasMatch(value.substring(start))) {
            return value.substring(0, start);
          }
        }
        return value;
      default:
        return value;
    }
  }

  String _applyPatternReplacement(
    String value,
    _ExpandedWord pattern,
    String replacement,
    _ParameterExpansionOperator operator,
  ) {
    final String patternText = _buildPatternText(pattern.segments);
    final bool anchorStart =
        operator == _ParameterExpansionOperator.replacePrefix;
    final bool anchorEnd =
        operator == _ParameterExpansionOperator.replaceSuffix;
    final RegExp matcher = _compileShellPattern(
      patternText,
      pathMode: false,
      anchorStart: anchorStart,
      anchorEnd: anchorEnd,
    );
    final Iterable<Match> matches = matcher.allMatches(value);
    if (matches.isEmpty) {
      return value;
    }

    if (operator != _ParameterExpansionOperator.replaceAll) {
      final Match match = matches.first;
      return value.replaceRange(match.start, match.end, replacement);
    }

    final StringBuffer buffer = StringBuffer();
    int cursor = 0;
    for (final Match match in matches) {
      if (match.start < cursor) {
        continue;
      }
      buffer.write(value.substring(cursor, match.start));
      buffer.write(replacement);
      cursor = match.end;
      if (match.start == match.end && cursor < value.length) {
        buffer.write(value[cursor]);
        cursor += 1;
      }
    }
    buffer.write(value.substring(cursor));
    return buffer.toString();
  }

  String _applyCaseConversion(
    String value, {
    required _ParameterExpansionOperator operator,
    required _ExpandedWord? pattern,
  }) {
    if (value.isEmpty) {
      return value;
    }

    final List<String> characters = value.runes
        .map((int rune) => String.fromCharCode(rune))
        .toList(growable: false);
    final RegExp? matcher = pattern == null || pattern.segments.isEmpty
        ? null
        : _compileShellPattern(
            _buildPatternText(pattern.segments),
            pathMode: false,
          );
    final bool uppercase =
        operator == _ParameterExpansionOperator.uppercaseFirst ||
        operator == _ParameterExpansionOperator.uppercaseAll;
    final bool transformAll =
        operator == _ParameterExpansionOperator.uppercaseAll ||
        operator == _ParameterExpansionOperator.lowercaseAll;

    if (matcher == null) {
      if (transformAll) {
        return uppercase ? value.toUpperCase() : value.toLowerCase();
      }
      characters[0] = uppercase
          ? characters[0].toUpperCase()
          : characters[0].toLowerCase();
      return characters.join();
    }

    for (int index = 0; index < characters.length; index += 1) {
      if (!matcher.hasMatch(characters[index])) {
        continue;
      }
      characters[index] = uppercase
          ? characters[index].toUpperCase()
          : characters[index].toLowerCase();
      if (!transformAll) {
        break;
      }
    }

    return characters.join();
  }

  _ArrayExpansionResult _buildArrayExpansionResult(
    List<String> values, {
    required bool quoted,
    required bool joinIntoSingleField,
  }) {
    if (values.isEmpty) {
      return _ArrayExpansionResult(
        scalarValue: '',
        argumentFields: joinIntoSingleField
            ? <_ExpandedField>[
                _singleExpandedField('', quoted: true, preserveEmpty: true),
              ]
            : const <_ExpandedField>[],
      );
    }

    if (joinIntoSingleField) {
      final String joined = _joinArrayExpansionValues(values);
      return _ArrayExpansionResult(
        scalarValue: joined,
        argumentFields: <_ExpandedField>[
          _singleExpandedField(joined, quoted: true, preserveEmpty: true),
        ],
      );
    }

    return _ArrayExpansionResult(
      scalarValue: _joinArrayExpansionValues(values),
      argumentFields: values
          .map(
            (String value) => _singleExpandedField(
              value,
              quoted: quoted,
              preserveEmpty: quoted,
            ),
          )
          .toList(growable: false),
    );
  }

  _ExpandedField _singleExpandedField(
    String value, {
    required bool quoted,
    required bool preserveEmpty,
  }) {
    if (value.isEmpty) {
      return _ExpandedField(
        segments: const <_ExpandedSegment>[],
        preserveEmpty: preserveEmpty,
      );
    }

    return _ExpandedField(
      segments: <_ExpandedSegment>[
        _ExpandedSegment(text: value, quoted: quoted, splittable: !quoted),
      ],
      preserveEmpty: preserveEmpty,
    );
  }

  String _joinArrayExpansionValues(List<String> values) =>
      values.join(_arrayJoinSeparator());

  String _arrayJoinSeparator() {
    final String ifs = environment['IFS'] ?? ' \t\n';
    return ifs.isEmpty ? ' ' : ifs[0];
  }

  String _expandLeadingTilde(String text) {
    if (!text.startsWith('~')) {
      return text;
    }

    final int slashIndex = text.indexOf('/');
    final String prefix = slashIndex == -1
        ? text
        : text.substring(0, slashIndex);
    final String suffix = slashIndex == -1 ? '' : text.substring(slashIndex);

    final String? replacement = switch (prefix) {
      '~' => environment['HOME'],
      '~+' => environment['PWD'] ?? environment.workingDirectory.path,
      '~-' => environment['OLDPWD'],
      _ => null,
    };
    if (replacement == null || replacement.isEmpty) {
      return text;
    }

    return '$replacement$suffix';
  }

  int _parameterLength(String name, String value) {
    if (name == '@' || name == '*' || name == '#') {
      return environment.positionalParametersSnapshot().length;
    }

    final _VariableReference? reference = _arrayLikeParameterReference(name);
    if (reference != null) {
      if (environment.hasIndexedArray(reference.name)) {
        return environment.indexedArraysSnapshot()[reference.name]!.length;
      }
      if (_scalarLikeArrayParameterIsSet(reference)) {
        return 1;
      }
      return 0;
    }

    return value.runes.length;
  }

  bool _isAssignableParameter(String name) =>
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(name);

  bool _isParameterName(String value) =>
      value == '?' ||
      value == '@' ||
      value == '*' ||
      value == '#' ||
      value == '0' ||
      RegExp(r'^[1-9][0-9]*$').hasMatch(value) ||
      _isAssignableParameter(value) ||
      _isVariableReferenceExpression(value);

  String _parseParameterName(String body) {
    if (body.isEmpty) {
      throw const DashSyntaxException('Expected parameter name');
    }

    final String first = body[0];
    if (first == '?' || first == '@' || first == '*' || first == '#') {
      return first;
    }

    if (RegExp(r'^[0-9]$').hasMatch(first)) {
      int end = 1;
      while (end < body.length && RegExp(r'^[0-9]$').hasMatch(body[end])) {
        end += 1;
      }
      return body.substring(0, end);
    }

    if (!_isAssignableParameter(first)) {
      throw DashSyntaxException('Invalid parameter expansion "{$body}"');
    }

    int end = 1;
    while (end < body.length && RegExp(r'^[A-Za-z0-9_]$').hasMatch(body[end])) {
      end += 1;
    }

    if (end < body.length && body[end] == '[') {
      int close = end + 1;
      while (close < body.length && body[close] != ']') {
        close += 1;
      }
      if (close >= body.length) {
        throw DashSyntaxException('Invalid parameter expansion "{$body}"');
      }
      return body.substring(0, close + 1);
    }

    return body.substring(0, end);
  }

  void _appendExpandedSegment(
    List<_ExpandedSegment> segments,
    String text, {
    required bool quoted,
    required bool splittable,
  }) {
    if (text.isEmpty) {
      return;
    }

    if (segments.isNotEmpty &&
        segments.last.quoted == quoted &&
        segments.last.splittable == splittable) {
      final _ExpandedSegment previous = segments.removeLast();
      segments.add(
        _ExpandedSegment(
          text: '${previous.text}$text',
          quoted: quoted,
          splittable: splittable,
        ),
      );
      return;
    }

    segments.add(
      _ExpandedSegment(text: text, quoted: quoted, splittable: splittable),
    );
  }

  List<_ExpandedField> _prependSegmentsToFirstField(
    List<_ExpandedField> fields,
    List<_ExpandedSegment> prefixSegments,
  ) {
    if (fields.isEmpty || prefixSegments.isEmpty) {
      return _cloneExpandedFields(fields);
    }

    final List<_ExpandedField> result = _cloneExpandedFields(fields);
    final _ExpandedField first = result.removeAt(0);
    result.insert(
      0,
      _ExpandedField(
        segments: _mergeExpandedSegments(prefixSegments, first.segments),
        preserveEmpty: first.preserveEmpty,
      ),
    );
    return result;
  }

  List<_ExpandedField> _appendSegmentsToLastField(
    List<_ExpandedField> fields,
    List<_ExpandedSegment> suffixSegments,
  ) {
    if (fields.isEmpty || suffixSegments.isEmpty) {
      return _cloneExpandedFields(fields);
    }

    final List<_ExpandedField> result = _cloneExpandedFields(fields);
    final _ExpandedField last = result.removeLast();
    result.add(
      _ExpandedField(
        segments: _mergeExpandedSegments(last.segments, suffixSegments),
        preserveEmpty: last.preserveEmpty,
      ),
    );
    return result;
  }

  List<_ExpandedField> _mergeExpandedFieldLists(
    List<_ExpandedField> left,
    List<_ExpandedField> right,
  ) {
    if (left.isEmpty) {
      return _cloneExpandedFields(right);
    }
    if (right.isEmpty) {
      return _cloneExpandedFields(left);
    }

    final List<_ExpandedField> result = _cloneExpandedFields(left);
    final _ExpandedField lastLeft = result.removeLast();
    final _ExpandedField firstRight = right.first;
    result.add(
      _ExpandedField(
        segments: _mergeExpandedSegments(
          lastLeft.segments,
          firstRight.segments,
        ),
        preserveEmpty: lastLeft.preserveEmpty || firstRight.preserveEmpty,
      ),
    );
    result.addAll(_cloneExpandedFields(right.skip(1).toList(growable: false)));
    return result;
  }

  List<_ExpandedField> _cloneExpandedFields(List<_ExpandedField> fields) {
    return fields
        .map(
          (_ExpandedField field) => _ExpandedField(
            segments: _copyExpandedSegments(field.segments),
            preserveEmpty: field.preserveEmpty,
          ),
        )
        .toList();
  }

  List<_ExpandedSegment> _copyExpandedSegments(
    List<_ExpandedSegment> segments,
  ) {
    return segments
        .map(
          (_ExpandedSegment segment) => _ExpandedSegment(
            text: segment.text,
            quoted: segment.quoted,
            splittable: segment.splittable,
          ),
        )
        .toList();
  }

  List<_ExpandedSegment> _mergeExpandedSegments(
    List<_ExpandedSegment> left,
    List<_ExpandedSegment> right,
  ) {
    final List<_ExpandedSegment> merged = _copyExpandedSegments(left);
    for (final _ExpandedSegment segment in right) {
      _appendExpandedSegment(
        merged,
        segment.text,
        quoted: segment.quoted,
        splittable: segment.splittable,
      );
    }
    return merged;
  }

  List<_ExpandedField> _applyFieldSplitting(_ExpandedWord expanded) {
    return _splitExpandedSegments(
      expanded.segments,
      preserveEmpty: expanded.preserveEmpty,
    );
  }

  List<Word> _expandBraceWords(Word word) {
    if (!environment.shellOptionEnabled('braceexpand')) {
      return <Word>[word];
    }

    for (int partIndex = 0; partIndex < word.parts.length; partIndex += 1) {
      final WordPart part = word.parts[partIndex];
      if (part is! LiteralPart || part.quoted) {
        continue;
      }

      final _BraceExpansion? expansion = _findBraceExpansion(part.text);
      if (expansion == null) {
        continue;
      }

      final List<Word> expandedWords = <Word>[];
      for (final String value in expansion.values) {
        final List<WordPart> parts = <WordPart>[
          ...word.parts.take(partIndex),
          if (expansion.prefix.isNotEmpty ||
              value.isNotEmpty ||
              expansion.suffix.isNotEmpty)
            LiteralPart(
              '${expansion.prefix}$value${expansion.suffix}',
              quoted: false,
            ),
          ...word.parts.skip(partIndex + 1),
        ];
        expandedWords.addAll(_expandBraceWords(Word(parts)));
      }
      return expandedWords;
    }

    return <Word>[word];
  }

  _BraceExpansion? _findBraceExpansion(String text) {
    for (int index = 0; index < text.length; index += 1) {
      if (text[index] != '{') {
        continue;
      }

      final int close = _findBraceClose(text, index);
      if (close == -1) {
        continue;
      }

      final List<String>? values = _parseBraceExpansionBody(
        text.substring(index + 1, close),
      );
      if (values == null) {
        continue;
      }

      return _BraceExpansion(
        prefix: text.substring(0, index),
        suffix: text.substring(close + 1),
        values: values,
      );
    }

    return null;
  }

  int _findBraceClose(String text, int openIndex) {
    int depth = 0;
    bool escaped = false;
    for (int index = openIndex; index < text.length; index += 1) {
      final String char = text[index];
      if (escaped) {
        escaped = false;
        continue;
      }
      if (char == r'\') {
        escaped = true;
        continue;
      }
      if (char == '{') {
        depth += 1;
        continue;
      }
      if (char == '}') {
        depth -= 1;
        if (depth == 0) {
          return index;
        }
      }
    }
    return -1;
  }

  List<String>? _parseBraceExpansionBody(String body) {
    final List<String> commaParts = _splitBraceExpansionAlternatives(body);
    if (commaParts.length > 1) {
      return commaParts;
    }

    return _expandBraceSequence(body);
  }

  List<String> _splitBraceExpansionAlternatives(String body) {
    final List<String> parts = <String>[];
    int depth = 0;
    bool escaped = false;
    int start = 0;

    for (int index = 0; index < body.length; index += 1) {
      final String char = body[index];
      if (escaped) {
        escaped = false;
        continue;
      }
      if (char == r'\') {
        escaped = true;
        continue;
      }
      if (char == '{') {
        depth += 1;
        continue;
      }
      if (char == '}') {
        if (depth > 0) {
          depth -= 1;
        }
        continue;
      }
      if (char == ',' && depth == 0) {
        parts.add(body.substring(start, index));
        start = index + 1;
      }
    }

    if (parts.isEmpty) {
      return const <String>[];
    }
    parts.add(body.substring(start));
    return parts;
  }

  List<String>? _expandBraceSequence(String body) {
    final RegExpMatch? numeric = RegExp(
      r'^(-?\d+)\.\.(-?\d+)(?:\.\.(-?\d+))?$',
    ).firstMatch(body);
    if (numeric != null) {
      final int start = int.parse(numeric.group(1)!);
      final int end = int.parse(numeric.group(2)!);
      int step =
          int.tryParse(numeric.group(3) ?? '') ?? (start <= end ? 1 : -1);
      if (step == 0) {
        return null;
      }
      if (start < end && step < 0) {
        step = -step;
      } else if (start > end && step > 0) {
        step = -step;
      }
      final int width = <int>[
        numeric.group(1)!.replaceFirst('-', '').length,
        numeric.group(2)!.replaceFirst('-', '').length,
      ].reduce((int left, int right) => left > right ? left : right);
      final List<String> values = <String>[];
      if (step > 0) {
        for (int value = start; value <= end; value += step) {
          values.add(_formatBraceNumericValue(value, width));
        }
      } else {
        for (int value = start; value >= end; value += step) {
          values.add(_formatBraceNumericValue(value, width));
        }
      }
      return values;
    }

    final RegExpMatch? alphabetic = RegExp(
      r'^([A-Za-z])\.\.([A-Za-z])(?:\.\.(-?\d+))?$',
    ).firstMatch(body);
    if (alphabetic == null) {
      return null;
    }

    final int start = alphabetic.group(1)!.codeUnitAt(0);
    final int end = alphabetic.group(2)!.codeUnitAt(0);
    int step =
        int.tryParse(alphabetic.group(3) ?? '') ?? (start <= end ? 1 : -1);
    if (step == 0) {
      return null;
    }
    if (start < end && step < 0) {
      step = -step;
    } else if (start > end && step > 0) {
      step = -step;
    }

    final List<String> values = <String>[];
    if (step > 0) {
      for (int value = start; value <= end; value += step) {
        values.add(String.fromCharCode(value));
      }
    } else {
      for (int value = start; value >= end; value += step) {
        values.add(String.fromCharCode(value));
      }
    }
    return values;
  }

  String _formatBraceNumericValue(int value, int width) {
    final String digits = value.abs().toString().padLeft(width, '0');
    return value < 0 ? '-$digits' : digits;
  }

  List<_ExpandedField> _splitExpandedSegments(
    List<_ExpandedSegment> segments, {
    required bool preserveEmpty,
  }) {
    if (segments.isEmpty) {
      return preserveEmpty
          ? const <_ExpandedField>[_ExpandedField.preserveEmpty()]
          : const <_ExpandedField>[];
    }

    final String ifs = environment['IFS'] ?? ' \t\n';
    if (ifs.isEmpty || !_hasFieldSplitDelimiter(segments, ifs)) {
      return <_ExpandedField>[
        _ExpandedField(segments: segments, preserveEmpty: preserveEmpty),
      ];
    }

    final Set<String> ifsChars = ifs.split('').toSet();
    final Set<String> ifsWhitespace = ifsChars
        .where(
          (final String char) => char == ' ' || char == '\t' || char == '\n',
        )
        .toSet();
    final Set<String> ifsNonWhitespace = ifsChars.difference(ifsWhitespace);
    final List<_FieldToken> tokens = <_FieldToken>[];

    for (final _ExpandedSegment segment in segments) {
      if (!segment.splittable) {
        tokens.add(_FieldToken.segment(segment));
        continue;
      }

      for (final String char in segment.text.split('')) {
        if (ifsWhitespace.contains(char)) {
          tokens.add(_FieldToken.whitespaceDelimiter());
          continue;
        }

        if (ifsNonWhitespace.contains(char)) {
          tokens.add(_FieldToken.nonWhitespaceDelimiter());
          continue;
        }

        tokens.add(
          _FieldToken.segment(
            _ExpandedSegment(
              text: char,
              quoted: segment.quoted,
              splittable: segment.splittable,
            ),
          ),
        );
      }
    }

    int start = 0;
    while (start < tokens.length && tokens[start].isWhitespaceDelimiter) {
      start += 1;
    }

    int end = tokens.length;
    while (end > start && tokens[end - 1].isWhitespaceDelimiter) {
      end -= 1;
    }

    if (start >= end) {
      return preserveEmpty
          ? const <_ExpandedField>[_ExpandedField.preserveEmpty()]
          : const <_ExpandedField>[];
    }

    final List<_ExpandedField> fields = <_ExpandedField>[];
    List<_ExpandedSegment> currentSegments = <_ExpandedSegment>[];
    bool previousWasNonWhitespaceDelimiter = false;

    void appendSegment(_ExpandedSegment segment) {
      if (segment.text.isEmpty) {
        return;
      }

      if (currentSegments.isNotEmpty &&
          currentSegments.last.quoted == segment.quoted &&
          currentSegments.last.splittable == segment.splittable) {
        final _ExpandedSegment previous = currentSegments.removeLast();
        currentSegments.add(
          _ExpandedSegment(
            text: '${previous.text}${segment.text}',
            quoted: segment.quoted,
            splittable: segment.splittable,
          ),
        );
        return;
      }

      currentSegments.add(segment);
    }

    void finalizeCurrent({required bool preserveEmptyField}) {
      if (currentSegments.isEmpty && !preserveEmptyField) {
        return;
      }

      fields.add(
        _ExpandedField(
          segments: List<_ExpandedSegment>.from(currentSegments),
          preserveEmpty: preserveEmptyField,
        ),
      );
      currentSegments = <_ExpandedSegment>[];
    }

    for (int index = start; index < end; index += 1) {
      final _FieldToken token = tokens[index];
      if (token.segment != null) {
        appendSegment(token.segment!);
        previousWasNonWhitespaceDelimiter = false;
        continue;
      }

      if (token.isWhitespaceDelimiter) {
        finalizeCurrent(preserveEmptyField: false);
        previousWasNonWhitespaceDelimiter = false;
        while (index + 1 < end && tokens[index + 1].isWhitespaceDelimiter) {
          index += 1;
        }
        continue;
      }

      if (currentSegments.isNotEmpty) {
        finalizeCurrent(preserveEmptyField: false);
      } else if (previousWasNonWhitespaceDelimiter || index == start) {
        finalizeCurrent(preserveEmptyField: true);
      }

      previousWasNonWhitespaceDelimiter = true;
      while (index + 1 < end && tokens[index + 1].isWhitespaceDelimiter) {
        index += 1;
      }
    }

    if (currentSegments.isNotEmpty) {
      finalizeCurrent(preserveEmptyField: false);
    } else if (previousWasNonWhitespaceDelimiter) {
      finalizeCurrent(preserveEmptyField: true);
    }

    return fields;
  }

  List<String> _expandArgumentWord(_ExpandedWord expanded) {
    final List<String> arguments = <String>[];
    if (expanded.argumentFields != null) {
      for (final _ExpandedField field in expanded.argumentFields!) {
        for (final _ExpandedField splitField in _splitExpandedSegments(
          field.segments,
          preserveEmpty: field.preserveEmpty,
        )) {
          arguments.addAll(_applyPathnameExpansion(splitField));
        }
      }
      return arguments;
    }

    for (final _ExpandedField field in _applyFieldSplitting(expanded)) {
      arguments.addAll(_applyPathnameExpansion(field));
    }
    return arguments;
  }

  List<String> _applyPathnameExpansion(_ExpandedField expanded) {
    if (expanded.value.isEmpty) {
      return expanded.preserveEmpty ? const <String>[''] : const <String>[];
    }

    if (environment.shellOptionEnabled('noglob')) {
      return <String>[expanded.value];
    }

    if (!_hasUnquotedPatternMeta(expanded.segments)) {
      return <String>[expanded.value];
    }

    final String pattern = _buildPatternText(expanded.segments);
    final List<String> matches = _expandFilesystemPattern(pattern);
    if (matches.isEmpty) {
      if (environment.shoptOptionEnabled('failglob')) {
        throw DashRuntimeException('no match: ${expanded.value}');
      }
      if (environment.shoptOptionEnabled('nullglob')) {
        return const <String>[];
      }
      return <String>[expanded.value];
    }

    return matches;
  }

  bool _matchesCasePattern(String subject, _ExpandedWord pattern) {
    final String patternText = _buildPatternText(pattern.segments);
    return _compileShellPattern(patternText, pathMode: false).hasMatch(subject);
  }

  bool _hasFieldSplitDelimiter(List<_ExpandedSegment> segments, String ifs) {
    final Set<String> ifsChars = ifs.split('').toSet();
    for (final _ExpandedSegment segment in segments) {
      if (!segment.splittable) {
        continue;
      }

      for (final String char in segment.text.split('')) {
        if (ifsChars.contains(char)) {
          return true;
        }
      }
    }

    return false;
  }

  bool _hasUnquotedPatternMeta(List<_ExpandedSegment> segments) {
    for (final _ExpandedSegment segment in segments) {
      if (segment.quoted) {
        continue;
      }

      if (_patternHasMeta(segment.text)) {
        return true;
      }
    }

    return false;
  }

  String _buildPatternText(List<_ExpandedSegment> segments) {
    final StringBuffer buffer = StringBuffer();
    for (final _ExpandedSegment segment in segments) {
      if (!segment.quoted) {
        buffer.write(segment.text);
        continue;
      }

      for (final String char in segment.text.split('')) {
        if (char == r'\' ||
            char == '*' ||
            char == '?' ||
            char == '[' ||
            char == ']') {
          buffer.write(r'\');
        }
        buffer.write(char);
      }
    }

    return buffer.toString();
  }

  List<String> _expandFilesystemPattern(String pattern) {
    final String separator = Platform.pathSeparator;
    final bool absolute = pattern.startsWith(separator);
    final List<String> rawSegments = pattern.split(separator);
    List<String> candidates = <String>[
      absolute ? separator : environment.workingDirectory.absolute.path,
    ];

    final int startIndex = absolute ? 1 : 0;
    for (int index = startIndex; index < rawSegments.length; index += 1) {
      final String segment = rawSegments[index];
      if (segment.isEmpty || segment == '.') {
        continue;
      }

      final List<String> next = <String>[];
      for (final String candidate in candidates) {
        if (segment == '..') {
          next.add(Directory(candidate).parent.path);
          continue;
        }

        if (!_patternHasMeta(segment)) {
          final String path = _joinPath(candidate, _unescapePattern(segment));
          if (FileSystemEntity.typeSync(path) !=
              FileSystemEntityType.notFound) {
            next.add(path);
          }
          continue;
        }

        final Directory directory = Directory(candidate);
        if (!directory.existsSync()) {
          continue;
        }

        final RegExp matcher = _compileShellPattern(
          segment,
          pathMode: true,
          caseSensitive: !environment.shoptOptionEnabled('nocaseglob'),
        );
        final bool allowHidden =
            environment.shoptOptionEnabled('dotglob') ||
            _patternStartsWithDot(segment);
        for (final FileSystemEntity entity in directory.listSync(
          followLinks: false,
        )) {
          final String name = _basename(entity.path);
          if (!allowHidden && name.startsWith('.')) {
            continue;
          }

          if (matcher.hasMatch(name)) {
            next.add(entity.path);
          }
        }
      }

      candidates = next;
      if (candidates.isEmpty) {
        return const <String>[];
      }
    }

    candidates.sort();
    return candidates
        .map((final String path) {
          if (absolute) {
            return path;
          }

          return _relativePathFromWorkingDirectory(path);
        })
        .toList(growable: false);
  }

  RegExp _compileShellPattern(
    String pattern, {
    required bool pathMode,
    bool anchorStart = true,
    bool anchorEnd = true,
    bool caseSensitive = true,
  }) {
    final StringBuffer buffer = StringBuffer();
    if (anchorStart) {
      buffer.write('^');
    }
    for (int index = 0; index < pattern.length; index += 1) {
      final String char = pattern[index];
      if (char == r'\' && index + 1 < pattern.length) {
        buffer.write(RegExp.escape(pattern[index + 1]));
        index += 1;
        continue;
      }

      switch (char) {
        case '*':
          buffer.write(pathMode ? '[^/]*' : '.*');
        case '?':
          buffer.write(pathMode ? '[^/]' : '.');
        case '[':
          final int closing = pattern.indexOf(']', index + 1);
          if (closing == -1) {
            buffer.write(r'\[');
            continue;
          }

          final String rawClass = pattern.substring(index + 1, closing);
          if (rawClass.isEmpty) {
            buffer.write(r'\[\]');
            index = closing;
            continue;
          }

          final StringBuffer classBuffer = StringBuffer('[');
          int classIndex = 0;
          if (rawClass.startsWith('!')) {
            classBuffer.write('^');
            classIndex = 1;
          } else if (rawClass.startsWith('^')) {
            classBuffer.write(r'\^');
            classIndex = 1;
          }

          for (; classIndex < rawClass.length; classIndex += 1) {
            final String classChar = rawClass[classIndex];
            if (classChar == r'\' && classIndex + 1 < rawClass.length) {
              classBuffer.write(RegExp.escape(rawClass[classIndex + 1]));
              classIndex += 1;
              continue;
            }

            if (classChar == r'\' ||
                classChar == '[' ||
                classChar == ']' ||
                classChar == '^') {
              classBuffer.write(r'\');
            }
            classBuffer.write(classChar);
          }

          classBuffer.write(']');
          buffer.write(classBuffer.toString());
          index = closing;
        default:
          buffer.write(RegExp.escape(char));
      }
    }

    if (anchorEnd) {
      buffer.write(r'$');
    }
    return RegExp(buffer.toString(), caseSensitive: caseSensitive);
  }

  bool _patternHasMeta(String pattern) {
    bool escaped = false;
    for (final String char in pattern.split('')) {
      if (escaped) {
        escaped = false;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        continue;
      }

      if (char == '*' || char == '?' || char == '[') {
        return true;
      }
    }

    return false;
  }

  bool _patternStartsWithDot(String pattern) {
    bool escaped = false;
    for (final String char in pattern.split('')) {
      if (escaped) {
        return char == '.';
      }

      if (char == r'\') {
        escaped = true;
        continue;
      }

      return char == '.';
    }

    return false;
  }

  String _unescapePattern(String pattern) {
    final StringBuffer buffer = StringBuffer();
    bool escaped = false;
    for (final String char in pattern.split('')) {
      if (escaped) {
        buffer.write(char);
        escaped = false;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        continue;
      }

      buffer.write(char);
    }

    if (escaped) {
      buffer.write(r'\');
    }

    return buffer.toString();
  }

  String _basename(String path) {
    final int index = path.lastIndexOf(Platform.pathSeparator);
    return index == -1 ? path : path.substring(index + 1);
  }

  String _joinPath(String base, String child) {
    if (base == Platform.pathSeparator) {
      return '${Platform.pathSeparator}$child';
    }

    return '$base${Platform.pathSeparator}$child';
  }

  String _relativePathFromWorkingDirectory(String absolutePath) {
    final List<String> fromSegments = Uri.directory(
      environment.workingDirectory.absolute.path,
    ).pathSegments.where((final String segment) => segment.isNotEmpty).toList();
    final List<String> toSegments = Uri.file(
      absolutePath,
    ).pathSegments.where((final String segment) => segment.isNotEmpty).toList();

    int common = 0;
    while (common < fromSegments.length &&
        common < toSegments.length &&
        fromSegments[common] == toSegments[common]) {
      common += 1;
    }

    final List<String> parts = <String>[
      for (int index = common; index < fromSegments.length; index += 1) '..',
      ...toSegments.sublist(common),
    ];

    return parts.isEmpty ? '.' : parts.join(Platform.pathSeparator);
  }

  DashExecutionResult _aggregateResult(
    _OutputAccumulator output,
    DashExecutionResult result,
  ) => output.build(
    exitCode: result.exitCode,
    shouldExit: result.shouldExit,
    shouldReturn: result.shouldReturn,
    suppressesErrexit: result.suppressesErrexit,
    loopControl: result.loopControl,
    loopControlLevels: result.loopControlLevels,
  );

  int? _openFileDescriptorLimit() => environment.ulimit('n', hard: false);

  int? _fileSizeLimitBytes() {
    final int? blocks = environment.ulimit('f', hard: false);
    return blocks == null ? null : blocks * 1024;
  }

  bool _canAllocateManagedFileDescriptors(int additional) {
    final int? limit = _openFileDescriptorLimit();
    if (limit == null) {
      return true;
    }
    final int current =
        3 + environment.allocatedFileDescriptorsSnapshot().length;
    return current + additional <= limit;
  }

  List<int> _fileSizeLimitError(String target) {
    return utf8.encode('dash: $target: file size limit exceeded\n');
  }

  DashExecutionResult _decrementLoopControl(DashExecutionResult result) {
    return DashExecutionResult(
      exitCode: result.exitCode,
      stdoutBytes: result.stdoutBytes,
      stderrBytes: result.stderrBytes,
      outputChunks: result.orderedOutputChunks,
      shouldExit: result.shouldExit,
      shouldReturn: result.shouldReturn,
      suppressesErrexit: result.suppressesErrexit,
      loopControl: result.loopControl,
      loopControlLevels: result.loopControlLevels - 1,
    );
  }

  String _stripTrailingNewlines(String value) {
    int end = value.length;
    while (end > 0) {
      final int codeUnit = value.codeUnitAt(end - 1);
      if (codeUnit != 0x0A && codeUnit != 0x0D) {
        break;
      }
      end -= 1;
    }
    return value.substring(0, end);
  }

  String _resolveRedirectionPath(String value) {
    if (value.isEmpty) {
      return '';
    }

    final Uri baseUri = Uri.directory(
      environment.workingDirectory.absolute.path,
    );
    return baseUri.resolve(value).toFilePath();
  }

  String _fileErrorMessage(FileSystemException error) =>
      error.osError?.message ?? error.message;

  Future<bool> _pathIsNamedPipe(String path) async {
    try {
      return _hasFileTypeBits(await FileStat.stat(path), _fifoTypeBits);
    } on FileSystemException {
      return false;
    }
  }

  int _defaultFileDescriptorForRedirection(RedirectionType type) {
    return switch (type) {
      RedirectionType.input => 0,
      RedirectionType.output => 1,
      RedirectionType.clobberOutput => 1,
      RedirectionType.append => 1,
      RedirectionType.readWrite => 0,
      RedirectionType.duplicateInput => 0,
      RedirectionType.duplicateOutput => 1,
      RedirectionType.outputAndError => 1,
      RedirectionType.appendOutputAndError => 1,
      RedirectionType.hereDocument => 0,
      RedirectionType.hereString => 0,
    };
  }

  List<int> _redirectionErrorMessage(String target, String message) =>
      utf8.encode('dash: $target: $message\n');

  List<int> _badFileDescriptorMessage(String target) =>
      utf8.encode('dash: bad file descriptor: $target\n');

  List<int> _joinStderr(BytesBuilder builder, List<int> extra) {
    builder.add(extra);
    return builder.takeBytes();
  }

  Future<void> _ignorePipeErrors(Future<void> future) async {
    try {
      await future;
    } catch (_) {}
  }

  _BackgroundJob? _coprocessJobForReadDescriptor(int fileDescriptor) {
    for (final _BackgroundJob job in _jobs.values) {
      if (job.coprocessReadFileDescriptor == fileDescriptor) {
        return job;
      }
    }
    return null;
  }
}

final class _ExpandedSegment {
  const _ExpandedSegment({
    required this.text,
    required this.quoted,
    required this.splittable,
  });

  final String text;
  final bool quoted;
  final bool splittable;
}

final class _ExpandedWord {
  const _ExpandedWord({
    required this.value,
    required this.segments,
    this.argumentFields,
    required this.processSubstitutions,
    required this.preserveEmpty,
    required this.stderrBytes,
    required this.lastCommandSubstitutionExitCode,
  });

  final String value;
  final List<_ExpandedSegment> segments;
  final List<_ExpandedField>? argumentFields;
  final List<_PreparedProcessSubstitution> processSubstitutions;
  final bool preserveEmpty;
  final List<int> stderrBytes;
  final int? lastCommandSubstitutionExitCode;

  int? mergeInto(int? current) => lastCommandSubstitutionExitCode ?? current;
}

final class _ExpandedField {
  const _ExpandedField({required this.segments, required this.preserveEmpty});

  const _ExpandedField.preserveEmpty()
    : segments = const <_ExpandedSegment>[],
      preserveEmpty = true;

  final List<_ExpandedSegment> segments;
  final bool preserveEmpty;

  String get value =>
      segments.map((final _ExpandedSegment segment) => segment.text).join();
}

final class _FieldToken {
  const _FieldToken.segment(_ExpandedSegment this.segment)
    : isWhitespaceDelimiter = false,
      isNonWhitespaceDelimiter = false;

  const _FieldToken.whitespaceDelimiter()
    : segment = null,
      isWhitespaceDelimiter = true,
      isNonWhitespaceDelimiter = false;

  const _FieldToken.nonWhitespaceDelimiter()
    : segment = null,
      isWhitespaceDelimiter = false,
      isNonWhitespaceDelimiter = true;

  final _ExpandedSegment? segment;
  final bool isWhitespaceDelimiter;
  final bool isNonWhitespaceDelimiter;
}

final class _CommandSubstitutionResult {
  const _CommandSubstitutionResult({
    required this.exitCode,
    required this.stdoutText,
    required this.stderrBytes,
  });

  final int exitCode;
  final String stdoutText;
  final List<int> stderrBytes;
}

final class _InlineInputProcessSubstitutionResult {
  const _InlineInputProcessSubstitutionResult({
    required this.stdoutBytes,
    required this.stderrBytes,
  });

  final List<int> stdoutBytes;
  final List<int> stderrBytes;
}

final class _ExpandedProcessSubstitutionResult {
  const _ExpandedProcessSubstitutionResult({
    required this.path,
    required this.processSubstitution,
    required this.stderrBytes,
  });

  final String path;
  final _PreparedProcessSubstitution processSubstitution;
  final List<int> stderrBytes;
}

final class _ExpandedArrayLiteral {
  const _ExpandedArrayLiteral({
    required this.values,
    required this.entries,
    required this.associative,
    required this.processSubstitutions,
    required this.stderrBytes,
    required this.lastCommandSubstitutionExitCode,
  });

  final Map<String, String> values;
  final List<_ExpandedArrayLiteralEntry> entries;
  final bool associative;
  final List<_PreparedProcessSubstitution> processSubstitutions;
  final List<int> stderrBytes;
  final int? lastCommandSubstitutionExitCode;

  int? mergeInto(int? current) => lastCommandSubstitutionExitCode ?? current;
}

final class _ArrayLiteralEntry {
  const _ArrayLiteralEntry({required this.key, required this.value});

  final String? key;
  final Word value;
}

final class _ExpandedArrayLiteralEntry {
  const _ExpandedArrayLiteralEntry({required this.key, required this.value});

  final String? key;
  final String value;
}

final class _MaterializedArrayAssignment {
  const _MaterializedArrayAssignment({
    required this.values,
    required this.associative,
  });

  final Map<String, String> values;
  final bool associative;
}

final class _ResolvedArraySubscript {
  const _ResolvedArraySubscript({
    required this.subscript,
    required this.processSubstitutions,
    required this.stderrBytes,
    required this.lastCommandSubstitutionExitCode,
  });

  final String subscript;
  final List<_PreparedProcessSubstitution> processSubstitutions;
  final List<int> stderrBytes;
  final int? lastCommandSubstitutionExitCode;
}

final class _NormalizedParameterName {
  const _NormalizedParameterName({
    required this.name,
    required this.processSubstitutions,
    required this.stderrBytes,
    required this.lastCommandSubstitutionExitCode,
  });

  final String name;
  final List<_PreparedProcessSubstitution> processSubstitutions;
  final List<int> stderrBytes;
  final int? lastCommandSubstitutionExitCode;
}

enum _ParameterExpansionOperator {
  simple,
  length,
  indices,
  prefixNamesStar,
  prefixNamesAt,
  indirect,
  shellQuote,
  decodeEscapes,
  promptExpand,
  declareTransform,
  attributes,
  quotedKeyValue,
  splitKeyValue,
  uppercaseOperator,
  uppercaseAllOperator,
  lowercaseOperator,
  defaultValue,
  assignDefault,
  alternateValue,
  errorIfUnset,
  substring,
  replaceFirst,
  replaceAll,
  replacePrefix,
  replaceSuffix,
  removePrefixShortest,
  removePrefixLongest,
  removeSuffixShortest,
  removeSuffixLongest,
  uppercaseFirst,
  uppercaseAll,
  lowercaseFirst,
  lowercaseAll,
}

final class _ParsedParameterExpansion {
  const _ParsedParameterExpansion({
    required this.name,
    required this.operator,
    required this.treatNullAsUnset,
    this.operandSource,
    this.secondaryOperandSource,
  });

  final String name;
  final _ParameterExpansionOperator operator;
  final bool treatNullAsUnset;
  final String? operandSource;
  final String? secondaryOperandSource;
}

final class _ResolvedParameterValue {
  const _ResolvedParameterValue({
    required this.value,
    required this.isSet,
    required this.fromVisibleVariables,
  });

  final String value;
  final bool isSet;
  final bool fromVisibleVariables;
}

final class _ParameterExpansionResult {
  const _ParameterExpansionResult({
    required this.value,
    this.argumentFields,
    required this.processSubstitutions,
    required this.stderrBytes,
    required this.lastCommandSubstitutionExitCode,
  });

  final String value;
  final List<_ExpandedField>? argumentFields;
  final List<_PreparedProcessSubstitution> processSubstitutions;
  final List<int> stderrBytes;
  final int? lastCommandSubstitutionExitCode;

  int? mergeInto(int? current) => lastCommandSubstitutionExitCode ?? current;
}

final class _ArrayExpansionResult {
  const _ArrayExpansionResult({
    required this.scalarValue,
    required this.argumentFields,
  });

  final String scalarValue;
  final List<_ExpandedField> argumentFields;
}

final class _BraceExpansion {
  const _BraceExpansion({
    required this.prefix,
    required this.suffix,
    required this.values,
  });

  final String prefix;
  final String suffix;
  final List<String> values;
}

final class _BuiltinAssignmentArgument {
  const _BuiltinAssignmentArgument({required this.name, required this.value});

  final String name;
  final String value;
}

final class _GrepOptions {
  const _GrepOptions({
    required this.patterns,
    required this.files,
    required this.fixedStrings,
    required this.ignoreCase,
    required this.lineNumber,
    required this.invertMatch,
    required this.countOnly,
    required this.quiet,
    required this.wordRegexp,
    required this.lineRegexp,
    required this.onlyMatching,
    required this.withFileName,
    required this.noFileName,
    required this.filesWithMatches,
    required this.filesWithoutMatch,
    required this.noMessages,
    required this.stdinLabel,
    required this.byteOffset,
    required this.nullFileName,
    required this.nullData,
    required this.lineBuffered,
    required this.perlRegexp,
    required this.beforeContext,
    required this.afterContext,
    required this.maxCount,
    required this.recursive,
    required this.directoryMode,
    required this.dereferenceRecursive,
    required this.includeGlobs,
    required this.excludeGlobs,
    required this.excludeDirGlobs,
    required this.binaryMode,
    required this.colorMode,
    required this.compressionMode,
  });

  final List<String> patterns;
  final List<String> files;
  final bool fixedStrings;
  final bool ignoreCase;
  final bool lineNumber;
  final bool invertMatch;
  final bool countOnly;
  final bool quiet;
  final bool wordRegexp;
  final bool lineRegexp;
  final bool onlyMatching;
  final bool withFileName;
  final bool noFileName;
  final bool filesWithMatches;
  final bool filesWithoutMatch;
  final bool noMessages;
  final String? stdinLabel;
  final bool byteOffset;
  final bool nullFileName;
  final bool nullData;
  final bool lineBuffered;
  final bool perlRegexp;
  final int beforeContext;
  final int afterContext;
  final int? maxCount;
  final bool recursive;
  final _GrepDirectoryMode directoryMode;
  final bool dereferenceRecursive;
  final List<String> includeGlobs;
  final List<String> excludeGlobs;
  final List<String> excludeDirGlobs;
  final _GrepBinaryMode binaryMode;
  final _GrepColorMode colorMode;
  final _GrepCompressionMode compressionMode;
}

enum _GrepDirectoryMode { read, skip, recurse }

sealed class _GrepParseResult {
  const _GrepParseResult();
}

final class _GrepParseSuccess extends _GrepParseResult {
  const _GrepParseSuccess(this.options);

  final _GrepOptions options;
}

final class _GrepParseFailure extends _GrepParseResult {
  const _GrepParseFailure(this.result);

  final DashExecutionResult result;
}

final class _GrepMatcher {
  const _GrepMatcher(this.pattern);

  final RegExp? pattern;

  bool matches(String line) => pattern?.hasMatch(line) ?? false;

  Iterable<String> onlyMatching(String line) sync* {
    if (pattern == null) {
      return;
    }

    for (final RegExpMatch match in pattern!.allMatches(line)) {
      yield match.group(0) ?? '';
    }
  }

  Iterable<RegExpMatch> onlyMatchingMatches(String line) sync* {
    if (pattern == null) {
      return;
    }

    yield* pattern!.allMatches(line);
  }

  String colorize(String line) {
    if (pattern == null) {
      return line;
    }

    final StringBuffer buffer = StringBuffer();
    int lastIndex = 0;
    for (final RegExpMatch match in pattern!.allMatches(line)) {
      final int start = match.start;
      final int end = match.end;
      if (start < lastIndex) {
        continue;
      }
      buffer.write(line.substring(lastIndex, start));
      final String matchedText = match.group(0) ?? '';
      buffer.write('\u001b[01;31m\u001b[K$matchedText\u001b[m\u001b[K');
      lastIndex = end;
      if (start == end) {
        if (end >= line.length) {
          break;
        }
        buffer.write(line.substring(end, end + 1));
        lastIndex = end + 1;
      }
    }
    buffer.write(line.substring(lastIndex));
    return buffer.toString();
  }
}

final class _GrepInputSource {
  const _GrepInputSource.stdin({String? label})
    : fromStdin = true,
      path = null,
      resolvedPath = null,
      errorMessage = null,
      displayName = label ?? '(standard input)';

  const _GrepInputSource.file({
    required String path,
    required String resolvedPath,
  }) : fromStdin = false,
       path = path,
       resolvedPath = resolvedPath,
       errorMessage = null,
       displayName = path;

  const _GrepInputSource.error({
    required this.displayName,
    required this.errorMessage,
  }) : fromStdin = false,
       path = null,
       resolvedPath = null;

  final bool fromStdin;
  final String? path;
  final String? resolvedPath;
  final String displayName;
  final String? errorMessage;
}

sealed class _GrepLoadedSourceResult {
  const _GrepLoadedSourceResult();
}

final class _GrepLoadedSourceSuccess extends _GrepLoadedSourceResult {
  const _GrepLoadedSourceSuccess(this.source);

  final _GrepLoadedSource source;
}

final class _GrepLoadedSourceFailure extends _GrepLoadedSourceResult {
  const _GrepLoadedSourceFailure(this.stderrBytes, {this.exitCode = 2});

  final List<int> stderrBytes;
  final int exitCode;
}

final class _GrepLoadedSource {
  const _GrepLoadedSource({required this.records, required this.isBinary});

  final List<_GrepRecord> records;
  final bool isBinary;
}

final class _GrepRecord {
  const _GrepRecord({required this.text, required this.byteOffset});

  final String text;
  final int byteOffset;
}

enum _GrepBinaryMode { binary, text, withoutMatch }
enum _GrepColorMode { never, always, auto }
enum _GrepCompressionMode { none, bzip2, lzma }

sealed class _GrepSourceResult {
  const _GrepSourceResult();
}

final class _GrepSourceSuccess extends _GrepSourceResult {
  const _GrepSourceSuccess({required this.stdoutBytes, required this.matched});

  final List<int> stdoutBytes;
  final bool matched;
}

final class _GrepSourceFailure extends _GrepSourceResult {
  const _GrepSourceFailure(this.stderrBytes, {this.exitCode = 2});

  final List<int> stderrBytes;
  final int exitCode;
}

final class _AwkOptions {
  const _AwkOptions({
    required this.programSource,
    required this.argv,
    required this.initialAssignments,
  });

  final String programSource;
  final List<String> argv;
  final List<MapEntry<String, String>> initialAssignments;
}

sealed class _AwkParseResult {
  const _AwkParseResult();
}

final class _AwkParseSuccess extends _AwkParseResult {
  const _AwkParseSuccess(this.options);

  final _AwkOptions options;
}

final class _AwkParseFailure extends _AwkParseResult {
  const _AwkParseFailure(this.result);

  final DashExecutionResult result;
}

final class _SedOptions {
  const _SedOptions({
    required this.commands,
    required this.files,
    required this.suppressAutoPrint,
    required this.extendedRegex,
    required this.inPlaceSuffix,
    required this.labelIndexes,
    required this.selectorCount,
  });

  final List<_SedCommand> commands;
  final List<String> files;
  final bool suppressAutoPrint;
  final bool extendedRegex;
  final String? inPlaceSuffix;
  final Map<String, int> labelIndexes;
  final int selectorCount;
}

sealed class _SedParseResult {
  const _SedParseResult();
}

final class _SedParseSuccess extends _SedParseResult {
  const _SedParseSuccess(this.options);

  final _SedOptions options;
}

final class _SedParseFailure extends _SedParseResult {
  const _SedParseFailure(this.result);

  final DashExecutionResult result;
}

enum _SedAddressKind { lineNumber, lastLine, pattern }

final class _SedAddress {
  const _SedAddress.lineNumber(this.lineNumber)
    : kind = _SedAddressKind.lineNumber,
      pattern = null;

  const _SedAddress.lastLine()
    : kind = _SedAddressKind.lastLine,
      lineNumber = null,
      pattern = null;

  const _SedAddress.pattern(this.pattern)
    : kind = _SedAddressKind.pattern,
      lineNumber = null;

  final _SedAddressKind kind;
  final int? lineNumber;
  final RegExp? pattern;

  bool matches(
    String line, {
    required int lineNumber,
    required bool isLastLine,
  }) {
    return switch (kind) {
      _SedAddressKind.lineNumber => this.lineNumber == lineNumber,
      _SedAddressKind.lastLine => isLastLine,
      _SedAddressKind.pattern => pattern!.hasMatch(line),
    };
  }
}

final class _SedSelector {
  const _SedSelector({
    required this.id,
    required this.startAddress,
    required this.endAddress,
    required this.inverted,
  });

  final int id;
  final _SedAddress startAddress;
  final _SedAddress? endAddress;
  final bool inverted;
}

enum _SedCommandType {
  label,
  branch,
  testBranch,
  print,
  printFirst,
  printLineNumber,
  listPattern,
  delete,
  deleteFirst,
  substitute,
  quit,
  next,
  appendNext,
  readFile,
  writeFile,
  transliterate,
  append,
  insert,
  change,
  copyToHold,
  appendToHold,
  getHold,
  appendHold,
  exchangeHold,
}

final class _SedCommand {
  const _SedCommand.label({
    required this.label,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.label,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.branch({
    this.label,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.branch,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.testBranch({
    this.label,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.testBranch,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.print({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.print,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.printFirst({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.printFirst,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.printLineNumber({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.printLineNumber,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.listPattern({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.listPattern,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.delete({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.delete,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.deleteFirst({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.deleteFirst,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.substitute({
    required this.pattern,
    required this.replacement,
    required this.global,
    required this.occurrence,
    required this.printOnSuccess,
    this.filePath,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.substitute,
       label = null,
       text = null,
       transliterateFrom = null,
       transliterateTo = null;

  const _SedCommand.quit({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.quit,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.next({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.next,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.appendNext({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.appendNext,
       label = null,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.append({
    required this.text,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.append,
       label = null,
       pattern = null,
       replacement = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.insert({
    required this.text,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.insert,
       label = null,
       pattern = null,
       replacement = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.change({
    required this.text,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.change,
       label = null,
       pattern = null,
       replacement = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.copyToHold({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.copyToHold,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false,
       label = null;

  const _SedCommand.appendToHold({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.appendToHold,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false,
       label = null;

  const _SedCommand.getHold({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.getHold,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false,
       label = null;

  const _SedCommand.appendHold({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.appendHold,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false,
       label = null;

  const _SedCommand.exchangeHold({
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.exchangeHold,
       text = null,
       filePath = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false,
       label = null;

  const _SedCommand.readFile({
    required this.filePath,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.readFile,
       label = null,
       text = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.writeFile({
    required this.filePath,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.writeFile,
       label = null,
       text = null,
       transliterateFrom = null,
       transliterateTo = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  const _SedCommand.transliterate({
    required this.transliterateFrom,
    required this.transliterateTo,
    this.inheritedSelectors = const <_SedSelector>[],
    this.startAddress,
    this.endAddress,
    this.invert = false,
  }) : type = _SedCommandType.transliterate,
       label = null,
       text = null,
       filePath = null,
       pattern = null,
       replacement = null,
       occurrence = null,
       printOnSuccess = false,
       global = false;

  final _SedCommandType type;
  final List<_SedSelector> inheritedSelectors;
  final _SedAddress? startAddress;
  final _SedAddress? endAddress;
  final bool invert;
  final String? label;
  final String? text;
  final String? filePath;
  final String? transliterateFrom;
  final String? transliterateTo;
  final RegExp? pattern;
  final String? replacement;
  final int? occurrence;
  final bool printOnSuccess;
  final bool global;
}

final class _SedScriptCursor {
  _SedScriptCursor(this._source);

  final String _source;
  int _index = 0;

  bool get isAtEnd => _index >= _source.length;

  String get peek => _source[_index];

  bool get atCommandSeparator =>
      !isAtEnd && (_source[_index] == ';' || _source[_index] == '\n');

  String advance() => _source[_index++];

  bool match(String value) {
    if (isAtEnd || _source[_index] != value) {
      return false;
    }
    _index += 1;
    return true;
  }

  void skipHorizontalWhitespace() {
    while (!isAtEnd) {
      final String character = _source[_index];
      if (character != ' ' && character != '\t') {
        break;
      }
      _index += 1;
    }
  }

  void skipCommandSeparators() {
    while (!isAtEnd) {
      final String character = _source[_index];
      if (character != ' ' &&
          character != '\t' &&
          character != '\n' &&
          character != ';') {
        break;
      }
      _index += 1;
    }
  }

  String readDelimited(String delimiter) {
    final StringBuffer buffer = StringBuffer();
    bool escaped = false;

    while (!isAtEnd) {
      final String character = advance();
      if (escaped) {
        if (character == delimiter || character == r'\') {
          buffer.write(character);
        } else {
          buffer.write(r'\');
          buffer.write(character);
        }
        escaped = false;
        continue;
      }

      if (character == r'\') {
        escaped = true;
        continue;
      }
      if (character == delimiter) {
        return buffer.toString();
      }
      buffer.write(character);
    }

    throw const _SedScriptException('unterminated sed expression');
  }

  String readRestOfLine() {
    final int start = _index;
    while (!isAtEnd && _source[_index] != '\n') {
      _index += 1;
    }
    return _source.substring(start, _index);
  }

  String readUntilCommandSeparator() {
    final int start = _index;
    while (!isAtEnd && !atCommandSeparator) {
      _index += 1;
    }
    return _source.substring(start, _index);
  }
}

final class _SedScriptException implements Exception {
  const _SedScriptException(this.message);

  final String message;
}

final class _SedInputSource {
  const _SedInputSource.stdin()
    : fromStdin = true,
      path = null,
      displayName = '(standard input)';

  const _SedInputSource.file(String path)
    : fromStdin = false,
      path = path,
      displayName = path;

  final bool fromStdin;
  final String? path;
  final String displayName;
}

sealed class _SedSourceReadResult {
  const _SedSourceReadResult();
}

final class _SedSourceReadSuccess extends _SedSourceReadResult {
  const _SedSourceReadSuccess(this.lines);

  final List<String> lines;
}

final class _SedSourceReadFailure extends _SedSourceReadResult {
  const _SedSourceReadFailure(this.stderrBytes);

  final List<int> stderrBytes;
}

final class _SedExecutionResult {
  const _SedExecutionResult({
    required this.stdoutBytes,
    required this.quitRequested,
  });

  final List<int> stdoutBytes;
  final bool quitRequested;
}

final class _SedInputCollection {
  const _SedInputCollection({
    required this.lines,
    required this.stderrBytes,
    required this.sawError,
  });

  final List<String> lines;
  final List<int> stderrBytes;
  final bool sawError;
}

final class _SedAddressApplication {
  const _SedAddressApplication({
    required this.applies,
    required this.enteredRange,
  });

  final bool applies;
  final bool enteredRange;
}

final class _SedSubstitutionResult {
  const _SedSubstitutionResult({
    required this.patternSpace,
    required this.substituted,
  });

  final String patternSpace;
  final bool substituted;
}

final class _SedExecutionException implements Exception {
  const _SedExecutionException(this.message);

  final String message;
}

final class _ShellOptionDefinition {
  const _ShellOptionDefinition({required this.name, this.shortName});

  final String name;
  final String? shortName;
}

final class _ShoptOptionDefinition {
  const _ShoptOptionDefinition({required this.name});

  final String name;
}

enum _CommandLookupKind { alias, keyword, function, builtin, internal, file }

final class _CommandLookupResult {
  const _CommandLookupResult.alias(this.value)
    : kind = _CommandLookupKind.alias,
      path = null;

  const _CommandLookupResult.keyword()
    : kind = _CommandLookupKind.keyword,
      value = null,
      path = null;

  const _CommandLookupResult.function()
    : kind = _CommandLookupKind.function,
      value = null,
      path = null;

  const _CommandLookupResult.builtin()
    : kind = _CommandLookupKind.builtin,
      value = null,
      path = null;

  const _CommandLookupResult.internal()
    : kind = _CommandLookupKind.internal,
      value = null,
      path = null;

  const _CommandLookupResult.file(this.path)
    : kind = _CommandLookupKind.file,
      value = null;

  final _CommandLookupKind kind;
  final String? value;
  final String? path;
}

final class _FileOwnerIds {
  const _FileOwnerIds({required this.userId, required this.groupId});

  final int userId;
  final int groupId;
}

final class _VariableReference {
  const _VariableReference({required this.name, required this.subscript});

  final String name;
  final String? subscript;
}

final class _TestArgumentCursor {
  _TestArgumentCursor(this._arguments);

  final List<String> _arguments;
  int _index = 0;

  bool get isAtEnd => _index >= _arguments.length;

  String get peek => _arguments[_index];

  bool match(String value) {
    if (isAtEnd || _arguments[_index] != value) {
      return false;
    }

    _index += 1;
    return true;
  }

  String advance() => _arguments[_index++];

  void consume(String value, String message) {
    if (!match(value)) {
      throw _TestSyntaxException(message);
    }
  }
}

final class _TestSyntaxException implements Exception {
  const _TestSyntaxException(this.message);

  final String message;
}

final class _TestEvaluation {
  const _TestEvaluation({required this.value, this.errorMessage});

  final bool value;
  final String? errorMessage;
}

final class _ConditionalCursor {
  _ConditionalCursor(this._tokens);

  final List<String> _tokens;
  int _index = 0;

  bool get isAtEnd => _index >= _tokens.length;

  String get peek => _tokens[_index];

  bool match(String value) {
    if (isAtEnd || _tokens[_index] != value) {
      return false;
    }

    _index += 1;
    return true;
  }

  String advance() => _tokens[_index++];

  void consume(String value, String message) {
    if (!match(value)) {
      throw _ConditionalSyntaxException(message);
    }
  }
}

final class _ConditionalSyntaxException implements Exception {
  const _ConditionalSyntaxException(this.message);

  final String message;
}

final class _ConditionalEvaluationResult {
  const _ConditionalEvaluationResult({
    required this.value,
    required this.stderrBytes,
  });

  final bool value;
  final List<int> stderrBytes;
}

final class _ArithmeticCursor {
  _ArithmeticCursor(this._tokens);

  final List<String> _tokens;
  int _index = 0;

  bool get isAtEnd => _index >= _tokens.length;

  String get peek => _tokens[_index];

  bool match(String value) {
    if (isAtEnd || _tokens[_index] != value) {
      return false;
    }

    _index += 1;
    return true;
  }

  String advance() => _tokens[_index++];

  void consume(String value, String message) {
    if (!match(value)) {
      throw _ArithmeticSyntaxException(message);
    }
  }
}

final class _ArithmeticReference {
  const _ArithmeticReference(this.name);

  final String name;
}

final class _ArithmeticValue {
  const _ArithmeticValue({required this.value, this.reference});

  const _ArithmeticValue.literal(this.value) : reference = null;

  final int value;
  final _ArithmeticReference? reference;
}

final class _ArithmeticEvaluationResult {
  const _ArithmeticEvaluationResult({
    required this.value,
    required this.stderrBytes,
  });

  final int value;
  final List<int> stderrBytes;
}

final class _ArithmeticSyntaxException implements Exception {
  const _ArithmeticSyntaxException(this.message);

  final String message;
}

final class _PreparedCommand {
  const _PreparedCommand({
    required this.commandPresent,
    required this.arguments,
    required this.argumentItems,
    required this.temporaryVariables,
    required this.redirections,
    required this.processSubstitutions,
    required this.expansionStderrBytes,
    required this.lastCommandSubstitutionExitCode,
  });

  final bool commandPresent;
  final List<String> arguments;
  final List<_PreparedArgumentItem> argumentItems;
  final Map<String, String> temporaryVariables;
  final List<_PreparedRedirection> redirections;
  final List<_PreparedProcessSubstitution> processSubstitutions;
  final List<int> expansionStderrBytes;
  final int? lastCommandSubstitutionExitCode;

  String get commandName => arguments.first;

  List<String> get commandArguments =>
      arguments.skip(1).toList(growable: false);

  bool get hasCompoundArgumentAssignments => argumentItems.any(
    (final _PreparedArgumentItem item) => item.isArrayLiteral,
  );

  bool get hasInputRedirections => redirections.any(
    (final _PreparedRedirection redirection) => redirection.isInputSource,
  );

  bool get hasOutputRedirections => redirections.any(
    (final _PreparedRedirection redirection) => redirection.isOutputFile,
  );

  bool get hasNonStreamableRedirections => redirections.any(
    (final _PreparedRedirection redirection) => !redirection.isStreamableSimple,
  );

  _PreparedRedirection? get lastInputRedirection {
    _PreparedRedirection? match;
    for (final _PreparedRedirection redirection in redirections) {
      if (redirection.isInputFile) {
        match = redirection;
      }
    }

    return match;
  }

  List<_PreparedRedirection> get outputRedirections => redirections
      .where(
        (final _PreparedRedirection redirection) => redirection.isOutputFile,
      )
      .toList(growable: false);
}

sealed class _PreparedArgumentItem {
  const _PreparedArgumentItem();

  bool get isArrayLiteral => this is _PreparedArrayLiteralArgument;
}

final class _PreparedWordArgument extends _PreparedArgumentItem {
  const _PreparedWordArgument(this.value);

  final String value;
}

final class _PreparedArrayLiteralArgument extends _PreparedArgumentItem {
  const _PreparedArrayLiteralArgument({
    required this.name,
    required this.values,
    required this.entries,
    required this.associative,
    required this.append,
  });

  final String name;
  final Map<String, String> values;
  final List<_ExpandedArrayLiteralEntry> entries;
  final bool associative;
  final bool append;
}

final class _PreparedRedirection {
  const _PreparedRedirection({
    required this.type,
    required this.fileDescriptor,
    required this.displayTarget,
    this.allocatedFileDescriptorName,
    this.path,
    this.duplicateTarget,
    this.inputBytes,
  });

  final RedirectionType type;
  final int fileDescriptor;
  final String displayTarget;
  final String? allocatedFileDescriptorName;
  final String? path;
  final String? duplicateTarget;
  final List<int>? inputBytes;

  bool get allocatesPersistentDescriptor => allocatedFileDescriptorName != null;

  bool get isInputSource =>
      !allocatesPersistentDescriptor &&
      fileDescriptor == 0 &&
      (type == RedirectionType.input ||
          type == RedirectionType.readWrite ||
          type == RedirectionType.duplicateInput ||
          type == RedirectionType.hereDocument ||
          type == RedirectionType.hereString);

  bool get isInputFile =>
      !allocatesPersistentDescriptor &&
      fileDescriptor == 0 &&
      type == RedirectionType.input;

  bool get isOutputFile =>
      !allocatesPersistentDescriptor &&
      (fileDescriptor == 1 || fileDescriptor == 2) &&
      (type == RedirectionType.output ||
          type == RedirectionType.clobberOutput ||
          type == RedirectionType.append ||
          type == RedirectionType.outputAndError ||
          type == RedirectionType.appendOutputAndError);

  bool get isStreamableSimple =>
      !allocatesPersistentDescriptor &&
          (type == RedirectionType.input && fileDescriptor == 0) ||
      ((type == RedirectionType.output ||
              type == RedirectionType.clobberOutput ||
              type == RedirectionType.append) &&
          fileDescriptor == 1);

  FileMode get fileMode =>
      type == RedirectionType.append ||
          type == RedirectionType.appendOutputAndError
      ? FileMode.append
      : FileMode.write;
}

final class _PreparedProcessSubstitution {
  _PreparedProcessSubstitution({
    required this.kind,
    required this.path,
    required this.temporaryDirectoryPath,
    required this.usesNamedPipe,
    this.completion,
    this.deferredProgram,
    this.environmentSnapshot,
  });

  final ProcessSubstitutionKind kind;
  final String path;
  final String temporaryDirectoryPath;
  final Future<DashExecutionResult>? completion;
  final bool usesNamedPipe;
  final Program? deferredProgram;
  final DashEnvironment? environmentSnapshot;
}

sealed class _RedirectionApplicationResult {
  const _RedirectionApplicationResult();
}

final class _RedirectionApplicationSuccess
    extends _RedirectionApplicationResult {
  const _RedirectionApplicationSuccess({
    required this.descriptors,
    required this.stdinDescriptor,
    required this.stdoutDescriptor,
    required this.stderrDescriptor,
  });

  final Map<int, _RuntimeFileDescriptor> descriptors;
  final _RuntimeFileDescriptor stdinDescriptor;
  final _RuntimeFileDescriptor stdoutDescriptor;
  final _RuntimeFileDescriptor stderrDescriptor;
}

final class _RedirectionApplicationFailure
    extends _RedirectionApplicationResult {
  const _RedirectionApplicationFailure(this.stderrBytes);

  final List<int> stderrBytes;
}

sealed class _RedirectionValidationResult {
  const _RedirectionValidationResult();
}

final class _RedirectionValidationSuccess extends _RedirectionValidationResult {
  const _RedirectionValidationSuccess();
}

final class _RedirectionValidationFailure extends _RedirectionValidationResult {
  const _RedirectionValidationFailure(this.stderrBytes);

  final List<int> stderrBytes;
}

final class _OutputWriteFailure {
  const _OutputWriteFailure(this.stderrBytes);

  final List<int> stderrBytes;
}

final class _ReadInputResult {
  const _ReadInputResult({this.line}) : stderrBytes = null;

  const _ReadInputResult.error(List<int> stderrBytes)
    : line = null,
      stderrBytes = stderrBytes;

  final String? line;
  final List<int>? stderrBytes;
}

final class _ReadDescriptorResolution {
  const _ReadDescriptorResolution({
    required this.fileDescriptor,
    required this.descriptor,
  }) : stderrBytes = null;

  const _ReadDescriptorResolution.error(this.stderrBytes)
    : fileDescriptor = 0,
      descriptor = null;

  final int fileDescriptor;
  final _RuntimeFileDescriptor? descriptor;
  final List<int>? stderrBytes;
}

final class _SelectInputPreparationResult {
  const _SelectInputPreparationResult({
    required this.lines,
    required this.stderrBytes,
    required this.interactiveTerminal,
    this.errorResult,
  });

  final List<String> lines;
  final List<int> stderrBytes;
  final bool interactiveTerminal;
  final DashExecutionResult? errorResult;
}

final class _ResolvedJobSelection {
  const _ResolvedJobSelection(this.jobs, {this.error});

  final List<_BackgroundJob> jobs;
  final String? error;
}

enum _BackgroundJobStatus { running, stopped, done }

final class _BackgroundJob {
  _BackgroundJob({
    required this.id,
    required this.command,
    this.coprocessName,
    this.coprocessReadFileDescriptor,
    this.temporaryDirectoryPath,
    this.onStatusChanged,
  });

  final int id;
  final String command;
  final String? coprocessName;
  final int? coprocessReadFileDescriptor;
  final String? temporaryDirectoryPath;
  final void Function(
    _BackgroundJob job,
    _BackgroundJobStatus previous,
    _BackgroundJobStatus current,
  )?
  onStatusChanged;
  Future<DashExecutionResult>? _resultFuture;
  DashExecutionResult? _completedResult;
  final Map<int, _TrackedBackgroundProcess> _processes =
      <int, _TrackedBackgroundProcess>{};
  _BackgroundJobStatus _lastKnownStatus = _BackgroundJobStatus.running;
  final List<Completer<_ForegroundJobWaitResult>> _foregroundWaiters =
      <Completer<_ForegroundJobWaitResult>>[];
  ProcessSignal? _lastStopSignal;
  bool _disowned = false;

  bool get isDone => _completedResult != null;
  _BackgroundJobStatus get lastKnownStatus => _lastKnownStatus;

  int? get displayPid {
    final List<int> pids = _sortedPids();
    return pids.isEmpty ? null : pids.first;
  }

  String get pidSummary => _sortedPids().join(' ');

  String get statusLabel => switch (_lastKnownStatus) {
    _BackgroundJobStatus.running => 'Running',
    _BackgroundJobStatus.stopped => 'Stopped',
    _BackgroundJobStatus.done => 'Done',
  };

  void attachResultFuture(Future<DashExecutionResult> resultFuture) {
    _resultFuture = resultFuture;
    resultFuture.then((DashExecutionResult result) {
      _setStatus(_BackgroundJobStatus.done, result: result);
      if (_disowned) {
        unawaited(dispose());
      }
    });
  }

  void registerProcesses(List<Process> processes) {
    for (final Process process in processes) {
      _processes.putIfAbsent(process.pid, () {
        final _TrackedBackgroundProcess tracked = _TrackedBackgroundProcess(
          process,
        );
        process.exitCode.then((int exitCode) {
          tracked
            ..exitCode = exitCode
            ..exited = true;
        });
        return tracked;
      });
    }
  }

  Future<_BackgroundJobStatus> refreshStatus() async {
    if (_completedResult != null) {
      _setStatus(_BackgroundJobStatus.done, result: _completedResult!);
      return _lastKnownStatus;
    }

    if (_processes.isEmpty) {
      _setStatus(_BackgroundJobStatus.running);
      return _lastKnownStatus;
    }

    bool hasLiveProcesses = false;
    for (final _TrackedBackgroundProcess tracked in _processes.values) {
      if (tracked.exited) {
        continue;
      }
      hasLiveProcesses = true;
    }

    if (!hasLiveProcesses && _completedResult != null) {
      _setStatus(_BackgroundJobStatus.done, result: _completedResult!);
    } else if (hasLiveProcesses &&
        _lastKnownStatus != _BackgroundJobStatus.stopped) {
      _setStatus(_BackgroundJobStatus.running);
    }
    return _lastKnownStatus;
  }

  Future<bool> sendSignal(ProcessSignal signal) async {
    bool delivered = false;
    for (final _TrackedBackgroundProcess tracked in _processes.values) {
      if (tracked.exited) {
        continue;
      }
      if (Process.killPid(tracked.pid, signal)) {
        delivered = true;
      }
    }
    if (delivered) {
      if (signal == ProcessSignal.sigcont) {
        _lastStopSignal = null;
        _setStatus(_BackgroundJobStatus.running);
      } else if (_isStopSignal(signal)) {
        _lastStopSignal = signal;
        _setStatus(_BackgroundJobStatus.stopped);
      }
    }
    return delivered;
  }

  Future<_ForegroundJobWaitResult> waitForForegroundControl() {
    if (_completedResult != null) {
      return Future<_ForegroundJobWaitResult>.value(
        _ForegroundJobWaitResult.completed(_completedResult!),
      );
    }
    if (_lastKnownStatus == _BackgroundJobStatus.stopped) {
      return Future<_ForegroundJobWaitResult>.value(
        _ForegroundJobWaitResult.stopped(_lastStopSignal),
      );
    }

    final Completer<_ForegroundJobWaitResult> completer =
        Completer<_ForegroundJobWaitResult>();
    _foregroundWaiters.add(completer);
    return completer.future;
  }

  Future<DashExecutionResult> wait() async {
    final DashExecutionResult result = await _resultFuture!;
    _setStatus(_BackgroundJobStatus.done, result: result);
    return result;
  }

  Future<void> dispose() async {
    if (temporaryDirectoryPath == null) {
      return;
    }

    try {
      await Directory(temporaryDirectoryPath!).delete(recursive: true);
    } on FileSystemException {
      // Ignore coprocess cleanup failures.
    }
  }

  void markDisowned() {
    _disowned = true;
  }

  List<int> _sortedPids() {
    final List<int> pids = _processes.keys.toList()..sort();
    return pids;
  }

  void _setStatus(_BackgroundJobStatus status, {DashExecutionResult? result}) {
    final _BackgroundJobStatus previous = _lastKnownStatus;
    if (result != null) {
      _completedResult = result;
    }
    _lastKnownStatus = status;
    if (previous != status) {
      if (!_disowned) {
        onStatusChanged?.call(this, previous, status);
      }
    }

    if (status == _BackgroundJobStatus.done) {
      final DashExecutionResult completedResult =
          _completedResult ??
          const DashExecutionResult(
            exitCode: 0,
            stdoutBytes: <int>[],
            stderrBytes: <int>[],
          );
      for (final Completer<_ForegroundJobWaitResult> completer
          in _foregroundWaiters) {
        if (!completer.isCompleted) {
          completer.complete(
            _ForegroundJobWaitResult.completed(completedResult),
          );
        }
      }
      _foregroundWaiters.clear();
      return;
    }

    if (status == _BackgroundJobStatus.stopped) {
      for (final Completer<_ForegroundJobWaitResult> completer
          in _foregroundWaiters) {
        if (!completer.isCompleted) {
          completer.complete(_ForegroundJobWaitResult.stopped(_lastStopSignal));
        }
      }
      _foregroundWaiters.clear();
    }
  }
}

final class _TrackedBackgroundProcess {
  _TrackedBackgroundProcess(this.process);

  final Process process;

  int get pid => process.pid;

  bool exited = false;
  int? exitCode;
}

bool _isStopSignal(ProcessSignal signal) =>
    signal == ProcessSignal.sigstop ||
    signal == ProcessSignal.sigtstp ||
    signal == ProcessSignal.sigttin ||
    signal == ProcessSignal.sigttou;

sealed class _DescriptorReadResult {
  const _DescriptorReadResult();
}

final class _DescriptorReadSuccess extends _DescriptorReadResult {
  const _DescriptorReadSuccess(this.bytes);

  final List<int> bytes;
}

final class _DescriptorReadFailure extends _DescriptorReadResult {
  const _DescriptorReadFailure(this.stderrBytes);

  final List<int> stderrBytes;
}

sealed class _DescriptorLineReadResult {
  const _DescriptorLineReadResult();
}

final class _DescriptorLineReadSuccess extends _DescriptorLineReadResult {
  const _DescriptorLineReadSuccess(this.line);

  final String? line;
}

final class _DescriptorLineReadFailure extends _DescriptorLineReadResult {
  const _DescriptorLineReadFailure(this.stderrBytes);

  final List<int> stderrBytes;
}

sealed class _FileDescriptorResourceOpenResult {
  const _FileDescriptorResourceOpenResult();
}

final class _FileDescriptorResourceOpenSuccess
    extends _FileDescriptorResourceOpenResult {
  const _FileDescriptorResourceOpenSuccess(this.resource);

  final DashFileDescriptorResource resource;
}

final class _FileDescriptorResourceOpenFailure
    extends _FileDescriptorResourceOpenResult {
  const _FileDescriptorResourceOpenFailure(this.stderrBytes);

  final List<int> stderrBytes;
}

final class _StartedExternalProcess {
  const _StartedExternalProcess(
    this.process, {
    this.bridgeTasks = const <Future<void>>[],
    this.finalizeCallback,
    this.cleanupCallback,
  });

  final Process process;
  final List<Future<void>> bridgeTasks;
  final Future<List<int>> Function()? finalizeCallback;
  final Future<void> Function()? cleanupCallback;

  Future<List<int>> finalize() async {
    for (final Future<void> task in bridgeTasks) {
      try {
        await task;
      } catch (_) {
        // Ignore bridge teardown failures and let reconciliation report
        // concrete file errors where possible.
      }
    }
    if (finalizeCallback != null) {
      return finalizeCallback!();
    }
    return const <int>[];
  }

  Future<void> cleanup() async {
    if (cleanupCallback != null) {
      await cleanupCallback!();
    }
  }
}

final class _ExternalProcessStartFailure implements Exception {
  const _ExternalProcessStartFailure(this.stderrBytes);

  final List<int> stderrBytes;
}

enum _ExternalDescriptorSetupMode {
  read,
  write,
  append,
  readWrite,
  duplicate,
  close,
}

final class _MaterializedExternalDescriptor {
  const _MaterializedExternalDescriptor({
    required this.fileDescriptor,
    required this.mode,
    this.argumentIndex,
    this.duplicateTarget,
    this.inputDuplicate = false,
    this.captureArgumentIndex,
  });

  const _MaterializedExternalDescriptor.read({
    required int fileDescriptor,
    required int argumentIndex,
    int? captureArgumentIndex,
  }) : this(
         fileDescriptor: fileDescriptor,
         mode: _ExternalDescriptorSetupMode.read,
         argumentIndex: argumentIndex,
         captureArgumentIndex: captureArgumentIndex,
       );

  const _MaterializedExternalDescriptor.write({
    required int fileDescriptor,
    required int argumentIndex,
  }) : this(
         fileDescriptor: fileDescriptor,
         mode: _ExternalDescriptorSetupMode.write,
         argumentIndex: argumentIndex,
       );

  const _MaterializedExternalDescriptor.close(int fileDescriptor)
    : this(
        fileDescriptor: fileDescriptor,
        mode: _ExternalDescriptorSetupMode.close,
      );

  const _MaterializedExternalDescriptor.duplicate({
    required int fileDescriptor,
    required int duplicateTarget,
    required bool inputDuplicate,
  }) : this(
         fileDescriptor: fileDescriptor,
         mode: _ExternalDescriptorSetupMode.duplicate,
         duplicateTarget: duplicateTarget,
         inputDuplicate: inputDuplicate,
       );

  final int fileDescriptor;
  final _ExternalDescriptorSetupMode mode;
  final int? argumentIndex;
  final int? duplicateTarget;
  final bool inputDuplicate;
  final int? captureArgumentIndex;

  String setupLine(String Function(int index) argumentReference) {
    return switch (mode) {
      _ExternalDescriptorSetupMode.close => 'exec $fileDescriptor>&-',
      _ExternalDescriptorSetupMode.read =>
        'exec $fileDescriptor< ${argumentReference(argumentIndex!)}',
      _ExternalDescriptorSetupMode.write =>
        'exec $fileDescriptor> ${argumentReference(argumentIndex!)}',
      _ExternalDescriptorSetupMode.append =>
        'exec $fileDescriptor>> ${argumentReference(argumentIndex!)}',
      _ExternalDescriptorSetupMode.readWrite =>
        'exec $fileDescriptor<> ${argumentReference(argumentIndex!)}',
      _ExternalDescriptorSetupMode.duplicate =>
        'exec $fileDescriptor${inputDuplicate ? '<' : '>'}&$duplicateTarget',
    };
  }

  String? captureLine(String Function(int index) argumentReference) {
    if (captureArgumentIndex == null) {
      return null;
    }
    return 'cat <&$fileDescriptor > ${argumentReference(captureArgumentIndex!)}';
  }
}

final class _ExternalDescriptorBridgeTask {
  const _ExternalDescriptorBridgeTask({required this.start});

  final Future<void> Function() start;

  Future<void> cleanup() async {}
}

final class _ExternalDescriptorMaterialization {
  const _ExternalDescriptorMaterialization({
    required this.descriptors,
    required this.setupArguments,
    required this.bridgeTasks,
    required this.finalize,
    required this.cleanup,
  });

  final List<_MaterializedExternalDescriptor> descriptors;
  final List<String> setupArguments;
  final List<_ExternalDescriptorBridgeTask> bridgeTasks;
  final Future<List<int>> Function() finalize;
  final Future<void> Function() cleanup;
}

final class _PendingJobNotification {
  const _PendingJobNotification(this.job, this.status);

  final _BackgroundJob job;
  final _BackgroundJobStatus status;
}

final class _ForegroundJobWaitResult {
  const _ForegroundJobWaitResult._({this.completedResult, this.signal});

  const _ForegroundJobWaitResult.completed(DashExecutionResult result)
    : this._(completedResult: result);

  const _ForegroundJobWaitResult.stopped(ProcessSignal? signal)
    : this._(signal: signal);

  final DashExecutionResult? completedResult;
  final ProcessSignal? signal;
}

enum _VirtualPipeMode { reader, writer }

final class _VirtualPipe {
  final ListQueue<int> _buffer = ListQueue<int>();
  Completer<void>? _dataAvailable;
  bool _writerClosed = false;
  bool _readerClosed = false;

  Future<void> write(List<int> bytes) async {
    if (_writerClosed || _readerClosed || bytes.isEmpty) {
      return;
    }

    _buffer.addAll(bytes);
    _signalReaders();
  }

  Future<List<int>> readAllBytes() async {
    while (!_writerClosed) {
      await _waitForDataOrClose();
    }

    final List<int> bytes = _takeAllBufferedBytes();
    _readerClosed = true;
    _signalReaders();
    return bytes;
  }

  Future<String?> readLine() async {
    while (true) {
      final int lineEnd = _indexOfLineEnding();
      if (lineEnd != -1) {
        return _takeLine(lineEnd);
      }

      if (_writerClosed) {
        if (_buffer.isEmpty) {
          _readerClosed = true;
          return null;
        }
        final String line = utf8.decode(_takeAllBufferedBytes());
        _readerClosed = true;
        _signalReaders();
        return line;
      }

      await _waitForDataOrClose();
    }
  }

  Future<void> pipeToSink(IOSink sink) async {
    try {
      while (true) {
        if (_buffer.isNotEmpty) {
          sink.add(_takeAllBufferedBytes());
          continue;
        }
        if (_writerClosed) {
          break;
        }
        await _waitForDataOrClose();
      }
    } finally {
      _readerClosed = true;
      _signalReaders();
      await sink.close();
    }
  }

  Future<void> closeWriter() async {
    _writerClosed = true;
    _signalReaders();
  }

  Future<void> closeReader() async {
    _readerClosed = true;
    _buffer.clear();
    _signalReaders();
  }

  Future<void> _waitForDataOrClose() {
    if (_buffer.isNotEmpty || _writerClosed || _readerClosed) {
      return Future<void>.value();
    }
    _dataAvailable ??= Completer<void>();
    return _dataAvailable!.future;
  }

  void _signalReaders() {
    final Completer<void>? completer = _dataAvailable;
    if (completer == null) {
      return;
    }
    _dataAvailable = null;
    if (!completer.isCompleted) {
      completer.complete();
    }
  }

  int _indexOfLineEnding() {
    int index = 0;
    for (final int byte in _buffer) {
      if (byte == 10 || byte == 13) {
        return index;
      }
      index += 1;
    }
    return -1;
  }

  String _takeLine(int lineEnd) {
    final List<int> lineBytes = <int>[];
    for (int index = 0; index < lineEnd; index += 1) {
      lineBytes.add(_buffer.removeFirst());
    }
    if (_buffer.isNotEmpty) {
      final int newline = _buffer.removeFirst();
      if (newline == 13 && _buffer.isNotEmpty && _buffer.first == 10) {
        _buffer.removeFirst();
      }
    }
    return utf8.decode(lineBytes);
  }

  List<int> _takeAllBufferedBytes() {
    if (_buffer.isEmpty) {
      return const <int>[];
    }
    final List<int> bytes = List<int>.from(_buffer);
    _buffer.clear();
    return bytes;
  }
}

enum _RuntimeFileDescriptorKind {
  inputBytes,
  resource,
  sink,
  virtualPipe,
  closed,
}

final class _RuntimeFileDescriptor {
  _RuntimeFileDescriptor.inputBytes(List<int> inputBytes)
    : kind = _RuntimeFileDescriptorKind.inputBytes,
      inputBytes = List<int>.from(inputBytes),
      resource = null,
      sink = null,
      targetPath = null,
      virtualPipe = null,
      virtualPipeMode = null;

  const _RuntimeFileDescriptor.resource(this.resource)
    : kind = _RuntimeFileDescriptorKind.resource,
      inputBytes = null,
      sink = null,
      targetPath = null,
      virtualPipe = null,
      virtualPipeMode = null;

  _RuntimeFileDescriptor.sink(this.sink, {this.targetPath})
    : kind = _RuntimeFileDescriptorKind.sink,
      inputBytes = null,
      resource = null,
      virtualPipe = null,
      virtualPipeMode = null;

  const _RuntimeFileDescriptor.virtualPipe(
    this.virtualPipe, {
    required this.virtualPipeMode,
  }) : kind = _RuntimeFileDescriptorKind.virtualPipe,
       inputBytes = null,
       resource = null,
       sink = null,
       targetPath = null;

  const _RuntimeFileDescriptor.closed()
    : kind = _RuntimeFileDescriptorKind.closed,
      inputBytes = null,
      resource = null,
      sink = null,
      targetPath = null,
      virtualPipe = null,
      virtualPipeMode = null;

  final _RuntimeFileDescriptorKind kind;
  final List<int>? inputBytes;
  final DashFileDescriptorResource? resource;
  final IOSink? sink;
  final String? targetPath;
  final _VirtualPipe? virtualPipe;
  final _VirtualPipeMode? virtualPipeMode;

  bool get readable =>
      kind == _RuntimeFileDescriptorKind.inputBytes ||
      (kind == _RuntimeFileDescriptorKind.virtualPipe &&
          virtualPipeMode == _VirtualPipeMode.reader) ||
      (kind == _RuntimeFileDescriptorKind.resource && resource!.readable);

  bool get writable =>
      kind == _RuntimeFileDescriptorKind.sink ||
      (kind == _RuntimeFileDescriptorKind.virtualPipe &&
          virtualPipeMode == _VirtualPipeMode.writer) ||
      (kind == _RuntimeFileDescriptorKind.resource && resource!.writable);
}

final class _HistoryExpansion {
  const _HistoryExpansion(this.value, this.endOffset);

  final String value;
  final int endOffset;
}

final class _ResolvedHistoryReference {
  const _ResolvedHistoryReference({
    required this.oneBasedIndex,
    required this.command,
  });

  final int oneBasedIndex;
  final String command;
}

enum _OutputChannel { stdout, stderr }

final class _OutputChunk {
  const _OutputChunk.stdout(this.bytes) : channel = _OutputChannel.stdout;

  const _OutputChunk.stderr(this.bytes) : channel = _OutputChannel.stderr;

  final _OutputChannel channel;
  final List<int> bytes;
}

final class _OutputAccumulator {
  final BytesBuilder _stdoutBuilder = BytesBuilder(copy: false);
  final BytesBuilder _stderrBuilder = BytesBuilder(copy: false);
  final List<_OutputChunk> _chunks = <_OutputChunk>[];

  void addStdout(List<int> bytes) {
    if (bytes.isEmpty) {
      return;
    }

    _stdoutBuilder.add(bytes);
    _chunks.add(_OutputChunk.stdout(bytes));
  }

  void addStderr(List<int> bytes) {
    if (bytes.isEmpty) {
      return;
    }

    _stderrBuilder.add(bytes);
    _chunks.add(_OutputChunk.stderr(bytes));
  }

  void addResult(DashExecutionResult result) {
    _stdoutBuilder.add(result.stdoutBytes);
    _stderrBuilder.add(result.stderrBytes);
    _chunks.addAll(result.orderedOutputChunks);
  }

  DashExecutionResult build({
    required int exitCode,
    bool shouldExit = false,
    bool shouldReturn = false,
    bool suppressesErrexit = false,
    DashLoopControl? loopControl,
    int loopControlLevels = 0,
  }) {
    return DashExecutionResult(
      exitCode: exitCode,
      stdoutBytes: _stdoutBuilder.takeBytes(),
      stderrBytes: _stderrBuilder.takeBytes(),
      outputChunks: List<_OutputChunk>.unmodifiable(_chunks),
      shouldExit: shouldExit,
      shouldReturn: shouldReturn,
      suppressesErrexit: suppressesErrexit,
      loopControl: loopControl,
      loopControlLevels: loopControlLevels,
    );
  }
}

final class _OutputRoutingResult {
  const _OutputRoutingResult({
    required this.stdoutBytes,
    required this.stderrBytes,
    required this.outputChunks,
    this.failure,
  });

  final List<int> stdoutBytes;
  final List<int> stderrBytes;
  final List<_OutputChunk> outputChunks;
  final _OutputWriteFailure? failure;
}
