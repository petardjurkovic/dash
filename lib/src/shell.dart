import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'ast.dart';
import 'builtin_registry.dart';
import 'environment.dart';
import 'error.dart';
import 'interpreter.dart';
import 'parser.dart';
import 'session_state.dart';
import 'trap_support.dart';

final class DashShell {
  DashShell({DashEnvironment? environment, BuiltinRegistry? externalBuiltins})
    : this._(environment ?? DashEnvironment(), externalBuiltins);

  DashShell._(this.environment, this._externalBuiltins)
    : _sessionState = DashSessionState() {
    _interpreter = DashInterpreter(
      environment,
      sessionState: _sessionState,
      externalBuiltins: _externalBuiltins,
    );
    environment.setArgv0(environment.argv0 ?? 'dash');
    if (stdin.hasTerminal && stdout.hasTerminal) {
      environment.setShellOption('monitor', true);
      environment.setShoptOption('expand_aliases', true);
    }
    environment.addTrapListener(_trapListener);
    _syncSignalTrapSubscriptions();
  }

  final DashEnvironment environment;
  final BuiltinRegistry? _externalBuiltins;
  final DashSessionState _sessionState;
  late final DashInterpreter _interpreter;
  final Map<String, StreamSubscription<ProcessSignal>> _signalSubscriptions =
      <String, StreamSubscription<ProcessSignal>>{};
  final Queue<String> _pendingSignalTraps = ListQueue<String>();
  int _ignoredEofCount = 0;
  late final void Function() _trapListener = _syncSignalTrapSubscriptions;

  Future<DashExecutionResult> execute(
    String source, {
    IOSink? stdout,
    IOSink? stderr,
    String? arg0,
    List<String>? positionalParameters,
    bool interactive = false,
  }) {
    return _execute(
      source,
      stdout: stdout,
      stderr: stderr,
      arg0: arg0,
      positionalParameters: positionalParameters,
      interactive: interactive,
    );
  }

  Future<bool> dispatchInteractiveSignal(ProcessSignal signal) async {
    if (await _interpreter.dispatchInteractiveSignal(signal)) {
      return true;
    }

    final String? trapName = normalizeDashTrapName('${signal.signalNumber}');
    if (trapName == null || environment.trapAction(trapName) == null) {
      return false;
    }

    _pendingSignalTraps.addLast(trapName);
    return true;
  }

  Future<void> close() async {
    environment.removeTrapListener(_trapListener);
    final List<Future<void>> cancellations = _signalSubscriptions.values
        .map((StreamSubscription<ProcessSignal> subscription) {
          return subscription.cancel();
        })
        .toList(growable: false);
    _signalSubscriptions.clear();
    await Future.wait<void>(cancellations);
  }

  Future<DashExecutionResult> _execute(
    String source, {
    IOSink? stdout,
    IOSink? stderr,
    String? arg0,
    List<String>? positionalParameters,
    bool interactive = false,
  }) async {
    if (arg0 != null) {
      environment.setArgv0(arg0);
    }
    if (positionalParameters != null) {
      environment.setPositionalParameters(positionalParameters);
    }

    final List<DashExecutionResult> leadingJobResults = interactive
        ? _drainJobNotifications(stdout: stdout, stderr: stderr)
        : const <DashExecutionResult>[];
    final List<DashExecutionResult> leadingTrapResults =
        await _drainPendingSignalTraps(stdout: stdout, stderr: stderr);
    final DashExecutionResult? leadingControlFlow = _lastControlFlowResult(
      leadingTrapResults,
    );
    if (leadingControlFlow != null) {
      return _combineResults(<DashExecutionResult>[
        ...leadingJobResults,
        ...leadingTrapResults,
      ], leadingControlFlow);
    }

    if (interactive) {
      _ignoredEofCount = 0;
      if (environment.shellOptionEnabled('histexpand')) {
        source = _expandHistory(source);
      }
      if (environment.shellOptionEnabled('history') &&
          source.trim().isNotEmpty) {
        _sessionState.addHistoryEntry(source);
      }
    }

    if (environment.shellOptionEnabled('verbose') && stderr != null) {
      stderr.write(source.endsWith('\n') ? source : '$source\n');
    }

    final Program program = parseDashProgram(
      source,
      aliases: environment.aliasesSnapshot(),
      expandAliases:
          interactive || environment.shoptOptionEnabled('expand_aliases'),
    );
    final DashExecutionResult commandResult = await _interpreter.executeProgram(
      program,
      stdout: stdout,
      stderr: stderr,
      topLevel: true,
    );
    final List<DashExecutionResult> trailingTrapResults =
        await _drainPendingSignalTraps(stdout: stdout, stderr: stderr);
    final List<DashExecutionResult> trailingJobResults =
        interactive && environment.shellOptionEnabled('notify')
        ? _drainJobNotifications(stdout: stdout, stderr: stderr)
        : const <DashExecutionResult>[];
    final List<DashExecutionResult> allResults = <DashExecutionResult>[
      ...leadingJobResults,
      ...leadingTrapResults,
      commandResult,
      ...trailingTrapResults,
      ...trailingJobResults,
    ];
    final DashExecutionResult? trailingControlFlow = _lastControlFlowResult(
      trailingTrapResults,
    );
    return _combineResults(allResults, trailingControlFlow ?? commandResult);
  }

  List<String> historySnapshot() => _sessionState.historySnapshot();

  bool handleInteractiveEof({IOSink? stderr}) {
    if (!environment.shellOptionEnabled('ignoreeof')) {
      return true;
    }

    _ignoredEofCount += 1;
    if (_ignoredEofCount >= 10) {
      return true;
    }

    stderr?.writeln('Use "exit" to leave shell.');
    return false;
  }

  String prompt({bool continuation = false}) {
    final String? configured = environment[continuation ? 'PS2' : 'PS1'];
    if (configured != null && configured.isNotEmpty) {
      return _interpreter.expandPromptString(configured);
    }

    if (continuation) {
      return '> ';
    }

    final String cwd = environment.workingDirectory.path;
    final String normalized = cwd.endsWith(Platform.pathSeparator)
        ? cwd.substring(0, cwd.length - 1)
        : cwd;
    final int separatorIndex = normalized.lastIndexOf(Platform.pathSeparator);
    final String label;
    if (normalized.isEmpty) {
      label = Platform.pathSeparator;
    } else if (separatorIndex == -1) {
      label = normalized;
    } else {
      label = normalized.substring(separatorIndex + 1);
    }

    return 'dash:$label\$ ';
  }

  bool isInteractiveInputComplete(String source) {
    try {
      parseDashProgram(
        source,
        aliases: environment.aliasesSnapshot(),
        expandAliases: environment.shoptOptionEnabled('expand_aliases'),
      );
      return true;
    } on DashSyntaxException catch (error) {
      final String message = error.message;
      return !(message.startsWith('Unterminated ') ||
          message.contains('Expected command after pipe') ||
          message.contains('Expected redirection target') ||
          message.contains('Expected here-document delimiter') ||
          message.contains('Expected ")"') ||
          message.contains('Expected "}"') ||
          message.contains('Expected "fi"') ||
          message.contains('Expected "done"') ||
          message.contains('Expected "esac"') ||
          message.contains('Expected "do"') ||
          message.contains('Expected "in" after case subject') ||
          message.contains('Expected here-document body'));
    }
  }

  String _expandHistory(String source) {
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
    if (next == '!') {
      if (_sessionState.historyLength == 0) {
        throw const DashRuntimeException('history expansion failed: !!');
      }
      return _HistoryExpansion(
        _sessionState.historySnapshot().last,
        start + 1,
      );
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
      final List<String> history = _sessionState.historySnapshot();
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
      final List<String> history = _sessionState.historySnapshot();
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
    final List<String> history = _sessionState.historySnapshot();
    for (int index = history.length - 1; index >= 0; index -= 1) {
      if (history[index].startsWith(prefix)) {
        return _HistoryExpansion(history[index], end);
      }
    }

    throw DashRuntimeException(
      'history expansion failed: ${source.substring(start, end + 1)}',
    );
  }

  bool _isDigit(String value) =>
      value.codeUnitAt(0) >= 48 && value.codeUnitAt(0) <= 57;

  bool _isHistoryBoundary(String value) =>
      value == ' ' ||
      value == '\t' ||
      value == '\n' ||
      value == '"' ||
      value == "'";

  Future<List<DashExecutionResult>> _drainPendingSignalTraps({
    IOSink? stdout,
    IOSink? stderr,
  }) async {
    final List<DashExecutionResult> results = <DashExecutionResult>[];
    while (_pendingSignalTraps.isNotEmpty) {
      final String name = _pendingSignalTraps.removeFirst();
      final DashExecutionResult? result = await _interpreter.runConfiguredTrap(
        name,
      );
      if (result == null) {
        continue;
      }
      result.writeTo(stdout: stdout, stderr: stderr);
      results.add(result);
      if (result.hasPendingControlFlow) {
        break;
      }
    }
    return results;
  }

  List<DashExecutionResult> _drainJobNotifications({
    IOSink? stdout,
    IOSink? stderr,
  }) {
    final DashExecutionResult result = _interpreter.drainJobNotifications();
    if (result.stdoutBytes.isEmpty && result.stderrBytes.isEmpty) {
      return const <DashExecutionResult>[];
    }

    result.writeTo(stdout: stdout, stderr: stderr);
    return <DashExecutionResult>[result];
  }

  DashExecutionResult _combineResults(
    List<DashExecutionResult> results,
    DashExecutionResult terminalResult,
  ) {
    if (results.isEmpty) {
      return terminalResult;
    }
    if (results.length == 1) {
      return results.single;
    }

    return DashExecutionResult.combine(
      results,
      exitCode: terminalResult.exitCode,
      shouldExit: terminalResult.shouldExit,
      shouldReturn: terminalResult.shouldReturn,
      suppressesErrexit: terminalResult.suppressesErrexit,
      loopControl: terminalResult.loopControl,
      loopControlLevels: terminalResult.loopControlLevels,
    );
  }

  DashExecutionResult? _lastControlFlowResult(
    List<DashExecutionResult> results,
  ) {
    for (int index = results.length - 1; index >= 0; index -= 1) {
      if (results[index].hasPendingControlFlow) {
        return results[index];
      }
    }
    return null;
  }

  void _syncSignalTrapSubscriptions() {
    final Set<String> desiredSignals = environment
        .trapsSnapshot()
        .keys
        .where((String name) => dashTrapSignal(name) != null)
        .toSet();
    final List<String> existing = _signalSubscriptions.keys.toList(
      growable: false,
    );
    for (final String name in existing) {
      if (desiredSignals.contains(name)) {
        continue;
      }
      unawaited(_signalSubscriptions.remove(name)?.cancel());
    }

    for (final String name in desiredSignals) {
      if (_signalSubscriptions.containsKey(name)) {
        continue;
      }

      final ProcessSignal signal = dashTrapSignal(name)!;
      try {
        _signalSubscriptions[name] = signal.watch().listen((_) {
          _pendingSignalTraps.addLast(name);
        });
      } on SignalException {
        // Ignore unsupported signals on the current platform.
      }
    }
  }
}

final class _HistoryExpansion {
  const _HistoryExpansion(this.value, this.endOffset);

  final String value;
  final int endOffset;
}
