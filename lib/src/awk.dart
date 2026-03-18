import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

final class DashAwkExecutionResult {
  const DashAwkExecutionResult({
    required this.stdoutBytes,
    required this.stderrBytes,
    this.exitCode = 0,
  });

  final List<int> stdoutBytes;
  final List<int> stderrBytes;
  final int exitCode;
}

final class DashAwkParseException implements Exception {
  const DashAwkParseException(this.message);

  final String message;
}

final class DashAwkRuntimeException implements Exception {
  const DashAwkRuntimeException(this.message);

  final String message;
}

DashAwkProgram parseDashAwkProgram(String source) {
  return _AwkParser(source).parse();
}

DashAwkExecutionResult executeDashAwkProgram(
  DashAwkProgram program, {
  required String stdinContent,
  String? stdinReadError,
  required List<MapEntry<String, String>> initialAssignments,
  required List<String> argv,
  String commandName = 'awk',
  String? workingDirectory,
  Map<String, String>? processEnvironment,
}) {
  return _AwkRuntime(
    program,
    stdinContent: stdinContent,
    stdinReadError: stdinReadError,
    initialAssignments: initialAssignments,
    argv: argv,
    commandName: commandName,
    workingDirectory: workingDirectory,
    processEnvironment: processEnvironment,
  ).execute();
}

final class DashAwkProgram {
  const DashAwkProgram({
    required this.functions,
    required this.beginRules,
    required this.mainRules,
    required this.endRules,
  });

  final Map<String, _AwkFunctionDefinition> functions;
  final List<_AwkRule> beginRules;
  final List<_AwkRule> mainRules;
  final List<_AwkRule> endRules;
}

enum _AwkRuleKind { begin, main, end }

final class _AwkRule {
  const _AwkRule({required this.kind, this.pattern, this.action});

  final _AwkRuleKind kind;
  final _AwkRulePattern? pattern;
  final _AwkAction? action;
}

sealed class _AwkRulePattern {
  const _AwkRulePattern();
}

final class _AwkExpressionRulePattern extends _AwkRulePattern {
  const _AwkExpressionRulePattern(this.expression);

  final _AwkExpression expression;
}

final class _AwkRangeRulePattern extends _AwkRulePattern {
  const _AwkRangeRulePattern({required this.start, required this.end});

  final _AwkExpression start;
  final _AwkExpression end;
}

final class _AwkFunctionDefinition {
  const _AwkFunctionDefinition({
    required this.name,
    required this.parameters,
    required this.body,
    this.arrayParameters = const <String>{},
  });

  final String name;
  final List<String> parameters;
  final _AwkBlockStatement body;
  final Set<String> arrayParameters;

  _AwkFunctionDefinition withArrayParameters(Set<String> names) {
    return _AwkFunctionDefinition(
      name: name,
      parameters: parameters,
      body: body,
      arrayParameters: names,
    );
  }
}

final class _AwkAction {
  const _AwkAction(this.statements);

  final List<_AwkStatement> statements;
}

sealed class _AwkStatement {
  const _AwkStatement();
}

final class _AwkBlockStatement extends _AwkStatement {
  const _AwkBlockStatement(this.statements);

  final List<_AwkStatement> statements;
}

final class _AwkPrintStatement extends _AwkStatement {
  const _AwkPrintStatement(this.arguments, {this.redirect});

  final List<_AwkExpression> arguments;
  final _AwkOutputRedirect? redirect;
}

final class _AwkPrintfStatement extends _AwkStatement {
  const _AwkPrintfStatement({
    required this.format,
    required this.arguments,
    this.redirect,
  });

  final _AwkExpression format;
  final List<_AwkExpression> arguments;
  final _AwkOutputRedirect? redirect;
}

final class _AwkAssignmentStatement extends _AwkStatement {
  const _AwkAssignmentStatement({
    required this.target,
    required this.operator,
    required this.value,
  });

  final _AwkAssignmentTarget target;
  final String operator;
  final _AwkExpression value;
}

final class _AwkIfStatement extends _AwkStatement {
  const _AwkIfStatement({
    required this.condition,
    required this.thenBranch,
    this.elseBranch,
  });

  final _AwkExpression condition;
  final _AwkStatement thenBranch;
  final _AwkStatement? elseBranch;
}

final class _AwkWhileStatement extends _AwkStatement {
  const _AwkWhileStatement({required this.condition, required this.body});

  final _AwkExpression condition;
  final _AwkStatement body;
}

final class _AwkDoWhileStatement extends _AwkStatement {
  const _AwkDoWhileStatement({required this.body, required this.condition});

  final _AwkStatement body;
  final _AwkExpression condition;
}

final class _AwkForStatement extends _AwkStatement {
  const _AwkForStatement({
    this.initializer,
    this.condition,
    this.update,
    required this.body,
  });

  final _AwkExpression? initializer;
  final _AwkExpression? condition;
  final _AwkExpression? update;
  final _AwkStatement body;
}

final class _AwkForInStatement extends _AwkStatement {
  const _AwkForInStatement({
    required this.variableName,
    required this.arrayName,
    required this.body,
  });

  final String variableName;
  final String arrayName;
  final _AwkStatement body;
}

final class _AwkNextStatement extends _AwkStatement {
  const _AwkNextStatement();
}

final class _AwkNextFileStatement extends _AwkStatement {
  const _AwkNextFileStatement();
}

final class _AwkBreakStatement extends _AwkStatement {
  const _AwkBreakStatement();
}

final class _AwkContinueStatement extends _AwkStatement {
  const _AwkContinueStatement();
}

final class _AwkReturnStatement extends _AwkStatement {
  const _AwkReturnStatement(this.value);

  final _AwkExpression? value;
}

final class _AwkDeleteStatement extends _AwkStatement {
  const _AwkDeleteStatement({required this.name, this.indices});

  final String name;
  final List<_AwkExpression>? indices;
}

final class _AwkExitStatement extends _AwkStatement {
  const _AwkExitStatement(this.value);

  final _AwkExpression? value;
}

final class _AwkExpressionStatement extends _AwkStatement {
  const _AwkExpressionStatement(this.expression);

  final _AwkExpression expression;
}

enum _AwkOutputRedirectMode { overwrite, append, pipe }

final class _AwkOutputRedirect {
  const _AwkOutputRedirect({required this.mode, required this.target});

  final _AwkOutputRedirectMode mode;
  final _AwkExpression target;
}

sealed class _AwkAssignmentTarget {
  const _AwkAssignmentTarget();
}

final class _AwkVariableTarget extends _AwkAssignmentTarget {
  const _AwkVariableTarget(this.name);

  final String name;
}

final class _AwkFieldTarget extends _AwkAssignmentTarget {
  const _AwkFieldTarget(this.indexExpression);

  final _AwkExpression indexExpression;
}

final class _AwkArrayTarget extends _AwkAssignmentTarget {
  const _AwkArrayTarget({required this.name, required this.indices});

  final String name;
  final List<_AwkExpression> indices;
}

sealed class _AwkExpression {
  const _AwkExpression();
}

final class _AwkStringLiteral extends _AwkExpression {
  const _AwkStringLiteral(this.value);

  final String value;
}

final class _AwkNumberLiteral extends _AwkExpression {
  const _AwkNumberLiteral(this.source);

  final String source;
}

final class _AwkRegexLiteral extends _AwkExpression {
  const _AwkRegexLiteral(this.source, this.pattern);

  final String source;
  final RegExp pattern;
}

final class _AwkVariableReference extends _AwkExpression {
  const _AwkVariableReference(this.name);

  final String name;
}

final class _AwkFieldReference extends _AwkExpression {
  const _AwkFieldReference(this.indexExpression);

  final _AwkExpression indexExpression;
}

final class _AwkArrayReference extends _AwkExpression {
  const _AwkArrayReference({required this.name, required this.indices});

  final String name;
  final List<_AwkExpression> indices;
}

final class _AwkCallExpression extends _AwkExpression {
  const _AwkCallExpression({required this.name, required this.arguments});

  final String name;
  final List<_AwkExpression> arguments;
}

final class _AwkUnaryExpression extends _AwkExpression {
  const _AwkUnaryExpression({required this.operator, required this.operand});

  final String operator;
  final _AwkExpression operand;
}

final class _AwkBinaryExpression extends _AwkExpression {
  const _AwkBinaryExpression({
    required this.operator,
    required this.left,
    required this.right,
  });

  final String operator;
  final _AwkExpression left;
  final _AwkExpression right;
}

final class _AwkConditionalExpression extends _AwkExpression {
  const _AwkConditionalExpression({
    required this.condition,
    required this.whenTrue,
    required this.whenFalse,
  });

  final _AwkExpression condition;
  final _AwkExpression whenTrue;
  final _AwkExpression whenFalse;
}

final class _AwkTupleExpression extends _AwkExpression {
  const _AwkTupleExpression(this.elements);

  final List<_AwkExpression> elements;
}

final class _AwkInExpression extends _AwkExpression {
  const _AwkInExpression({required this.element, required this.arrayName});

  final _AwkExpression element;
  final String arrayName;
}

final class _AwkAssignmentExpression extends _AwkExpression {
  const _AwkAssignmentExpression({
    required this.target,
    required this.operator,
    required this.value,
  });

  final _AwkAssignmentTarget target;
  final String operator;
  final _AwkExpression value;
}

enum _AwkGetlineSourceMode { currentInput, file, pipe }

final class _AwkGetlineExpression extends _AwkExpression {
  const _AwkGetlineExpression({
    this.target,
    this.source,
    this.sourceMode = _AwkGetlineSourceMode.currentInput,
  });

  final _AwkAssignmentTarget? target;
  final _AwkExpression? source;
  final _AwkGetlineSourceMode sourceMode;
}

final class _AwkConcatenation extends _AwkExpression {
  const _AwkConcatenation(this.parts);

  final List<_AwkExpression> parts;
}

final class _AwkUpdateExpression extends _AwkExpression {
  const _AwkUpdateExpression({
    required this.target,
    required this.operator,
    required this.isPrefix,
  });

  final _AwkAssignmentTarget target;
  final String operator;
  final bool isPrefix;
}

final class _AwkParser {
  _AwkParser(String source) : _cursor = _AwkCursor(source);

  final _AwkCursor _cursor;
  int _outputRedirectDepth = 0;
  int _expressionNestingDepth = 0;
  _AwkRuleKind? _currentRuleKind;
  int _functionDepth = 0;

  DashAwkProgram parse() {
    Map<String, _AwkFunctionDefinition> functions =
        <String, _AwkFunctionDefinition>{};
    final List<_AwkRule> beginRules = <_AwkRule>[];
    final List<_AwkRule> mainRules = <_AwkRule>[];
    final List<_AwkRule> endRules = <_AwkRule>[];

    while (true) {
      _cursor.skipRuleSeparators();
      if (_cursor.isAtEnd) {
        break;
      }

      if (_cursor.peekKeyword('function')) {
        final _AwkFunctionDefinition function = _parseFunctionDefinition();
        if (functions.containsKey(function.name)) {
          throw DashAwkParseException(
            'duplicate awk function `${function.name}`',
          );
        }
        functions[function.name] = function;
        continue;
      }

      final _AwkRule rule = _parseRule();
      switch (rule.kind) {
        case _AwkRuleKind.begin:
          beginRules.add(rule);
        case _AwkRuleKind.main:
          mainRules.add(rule);
        case _AwkRuleKind.end:
          endRules.add(rule);
      }
    }

    functions = _AwkSemanticAnalyzer(
      functions: functions,
      beginRules: beginRules,
      mainRules: mainRules,
      endRules: endRules,
    ).analyze();

    return DashAwkProgram(
      functions: functions,
      beginRules: beginRules,
      mainRules: mainRules,
      endRules: endRules,
    );
  }

  _AwkFunctionDefinition _parseFunctionDefinition() {
    _cursor.consumeKeyword('function');
    _cursor.skipHorizontalWhitespaceAndComments();
    final String name = _readName(
      context: 'function name',
      disallowSpecialVariables: true,
      disallowBuiltinFunctions: true,
    );
    _cursor.skipHorizontalWhitespaceAndComments();
    _cursor.expect('(');
    final List<String> parameters = <String>[];
    _cursor.skipHorizontalWhitespaceAndComments();
    if (!_cursor.match(')')) {
      while (true) {
        final String parameter = _readName(
          context: 'function parameter',
          disallowSpecialVariables: true,
          disallowBuiltinFunctions: true,
        );
        if (parameters.contains(parameter)) {
          throw DashAwkParseException(
            'duplicate parameter `$parameter` in function `$name`',
          );
        }
        parameters.add(parameter);
        _cursor.skipHorizontalWhitespaceAndComments();
        if (_cursor.match(')')) {
          break;
        }
        _cursor.expect(',');
        _cursor.skipHorizontalWhitespaceAndComments();
      }
    }
    _cursor.skipWhitespaceAndComments();
    return _AwkFunctionDefinition(
      name: name,
      parameters: parameters,
      body: _withFunctionContext(_parseBlockStatement),
    );
  }

  _AwkRule _parseRule() {
    if (_cursor.peekKeyword('BEGIN')) {
      _cursor.consumeKeyword('BEGIN');
      _cursor.skipHorizontalWhitespaceAndComments();
      return _AwkRule(
        kind: _AwkRuleKind.begin,
        action: _withRuleContext(_AwkRuleKind.begin, _parseActionBlock),
      );
    }
    if (_cursor.peekKeyword('END')) {
      _cursor.consumeKeyword('END');
      _cursor.skipHorizontalWhitespaceAndComments();
      return _AwkRule(
        kind: _AwkRuleKind.end,
        action: _withRuleContext(_AwkRuleKind.end, _parseActionBlock),
      );
    }
    if (_cursor.match('{')) {
      return _AwkRule(
        kind: _AwkRuleKind.main,
        action: _withRuleContext(_AwkRuleKind.main, _parseActionBlockBody),
      );
    }

    final _AwkExpression startPattern = _parseExpression();
    _cursor.skipHorizontalWhitespaceAndComments();
    _AwkRulePattern pattern = _AwkExpressionRulePattern(startPattern);
    if (_cursor.match(',')) {
      _cursor.skipHorizontalWhitespaceAndComments();
      pattern = _AwkRangeRulePattern(
        start: startPattern,
        end: _parseExpression(),
      );
    }
    _cursor.skipHorizontalWhitespaceAndComments();
    if (_cursor.match('{')) {
      return _AwkRule(
        kind: _AwkRuleKind.main,
        pattern: pattern,
        action: _withRuleContext(_AwkRuleKind.main, _parseActionBlockBody),
      );
    }
    _requireRuleBoundary();
    return _AwkRule(kind: _AwkRuleKind.main, pattern: pattern);
  }

  _AwkAction _parseActionBlock() {
    return _AwkAction(_parseBlockStatement().statements);
  }

  _AwkAction _parseActionBlockBody() {
    final List<_AwkStatement> statements = <_AwkStatement>[];
    while (true) {
      _cursor.skipStatementSeparators();
      if (_cursor.match('}')) {
        break;
      }
      if (_cursor.isAtEnd) {
        throw const DashAwkParseException('missing }');
      }
      statements.add(_parseStatement());
    }
    return _AwkAction(statements);
  }

  _AwkBlockStatement _parseBlockStatement() {
    if (!_cursor.match('{')) {
      throw const DashAwkParseException('expected {');
    }
    return _AwkBlockStatement(_parseActionBlockBody().statements);
  }

  _AwkStatement _parseStatement() {
    if (_cursor.match('{')) {
      return _AwkBlockStatement(_parseActionBlockBody().statements);
    }
    if (_cursor.peekKeyword('if')) {
      _cursor.consumeKeyword('if');
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect('(');
      final _AwkExpression condition = _parseExpression();
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect(')');
      _cursor.skipWhitespaceAndComments();
      final _AwkStatement thenBranch = _parseStatement();
      _cursor.skipStatementSeparators();
      _AwkStatement? elseBranch;
      if (_cursor.peekKeyword('else')) {
        _cursor.consumeKeyword('else');
        _cursor.skipWhitespaceAndComments();
        elseBranch = _parseStatement();
      }
      return _AwkIfStatement(
        condition: condition,
        thenBranch: thenBranch,
        elseBranch: elseBranch,
      );
    }
    if (_cursor.peekKeyword('do')) {
      _cursor.consumeKeyword('do');
      _cursor.skipWhitespaceAndComments();
      final _AwkStatement body = _parseStatement();
      _cursor.skipWhitespaceAndComments();
      _cursor.consumeKeyword('while');
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect('(');
      final _AwkExpression condition = _parseExpression();
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect(')');
      return _AwkDoWhileStatement(body: body, condition: condition);
    }
    if (_cursor.peekKeyword('while')) {
      _cursor.consumeKeyword('while');
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect('(');
      final _AwkExpression condition = _parseExpression();
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect(')');
      _cursor.skipWhitespaceAndComments();
      return _AwkWhileStatement(condition: condition, body: _parseStatement());
    }
    if (_cursor.peekKeyword('for')) {
      return _parseForStatement();
    }
    if (_cursor.peekKeyword('print')) {
      _cursor.consumeKeyword('print');
      return _parsePrintStatement();
    }
    if (_cursor.peekKeyword('printf')) {
      _cursor.consumeKeyword('printf');
      _cursor.skipHorizontalWhitespaceAndComments();
      _outputRedirectDepth += 1;
      try {
        final _AwkExpression format = _parseExpression();
        final List<_AwkExpression> arguments = <_AwkExpression>[];
        while (true) {
          _cursor.skipHorizontalWhitespaceAndComments();
          if (!_cursor.match(',')) {
            break;
          }
          _cursor.skipHorizontalWhitespaceAndComments();
          arguments.add(_parseExpression());
        }
        final _AwkOutputRedirect? redirect = _parseOptionalOutputRedirect();
        return _AwkPrintfStatement(
          format: format,
          arguments: arguments,
          redirect: redirect,
        );
      } finally {
        _outputRedirectDepth -= 1;
      }
    }
    if (_cursor.peekKeyword('next')) {
      _ensureNextAllowed('next');
      _cursor.consumeKeyword('next');
      return const _AwkNextStatement();
    }
    if (_cursor.peekKeyword('nextfile')) {
      _ensureNextAllowed('nextfile');
      _cursor.consumeKeyword('nextfile');
      return const _AwkNextFileStatement();
    }
    if (_cursor.peekKeyword('break')) {
      _cursor.consumeKeyword('break');
      return const _AwkBreakStatement();
    }
    if (_cursor.peekKeyword('continue')) {
      _cursor.consumeKeyword('continue');
      return const _AwkContinueStatement();
    }
    if (_cursor.peekKeyword('return')) {
      _ensureReturnAllowed();
      _cursor.consumeKeyword('return');
      _cursor.skipHorizontalWhitespaceAndComments();
      if (_cursor.isAtEnd ||
          _cursor.peek == '}' ||
          _cursor.peek == ';' ||
          _cursor.peek == '\n') {
        return const _AwkReturnStatement(null);
      }
      return _AwkReturnStatement(_parseExpression());
    }
    if (_cursor.peekKeyword('delete')) {
      _cursor.consumeKeyword('delete');
      _cursor.skipHorizontalWhitespaceAndComments();
      final String name = _readName(
        context: 'array name',
        disallowBuiltinFunctions: true,
      );
      _cursor.skipHorizontalWhitespaceAndComments();
      List<_AwkExpression>? indices;
      if (_cursor.match('[')) {
        indices = _parseSubscriptExpressions();
      }
      return _AwkDeleteStatement(name: name, indices: indices);
    }
    if (_cursor.peekKeyword('exit')) {
      _cursor.consumeKeyword('exit');
      _cursor.skipHorizontalWhitespaceAndComments();
      if (_cursor.isAtEnd ||
          _cursor.peek == '}' ||
          _cursor.peek == ';' ||
          _cursor.peek == '\n') {
        return const _AwkExitStatement(null);
      }
      return _AwkExitStatement(_parseExpression());
    }

    final int start = _cursor.index;
    final _AwkAssignmentTarget? target = _tryParseAssignmentTarget();
    if (target != null) {
      _cursor.skipHorizontalWhitespaceAndComments();
      final String? operator = _cursor.matchAssignmentOperator();
      if (operator != null) {
        _cursor.skipHorizontalWhitespaceAndComments();
        return _AwkAssignmentStatement(
          target: _validatedAssignmentTarget(target),
          operator: operator,
          value: _parseExpression(),
        );
      }
    }
    _cursor.index = start;
    return _AwkExpressionStatement(_parseExpression());
  }

  _AwkStatement _parseForStatement() {
    _cursor.consumeKeyword('for');
    _cursor.skipHorizontalWhitespaceAndComments();
    _cursor.expect('(');
    _cursor.skipHorizontalWhitespaceAndComments();

    final int lookaheadStart = _cursor.index;
    if (_cursor.peekIsIdentifierStart) {
      final String variableName = _readName(
        context: 'loop variable',
        disallowBuiltinFunctions: true,
      );
      _cursor.skipHorizontalWhitespaceAndComments();
      if (_cursor.peekKeyword('in')) {
        _cursor.consumeKeyword('in');
        _cursor.skipHorizontalWhitespaceAndComments();
        final String arrayName = _readName(
          context: 'array name',
          disallowBuiltinFunctions: true,
        );
        _cursor.skipHorizontalWhitespaceAndComments();
        _cursor.expect(')');
        _cursor.skipWhitespaceAndComments();
        return _AwkForInStatement(
          variableName: variableName,
          arrayName: arrayName,
          body: _parseStatement(),
        );
      }
    }
    _cursor.index = lookaheadStart;

    _AwkExpression? initializer;
    _AwkExpression? condition;
    _AwkExpression? update;

    if (!_cursor.match(';')) {
      initializer = _parseExpression();
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect(';');
    }
    _cursor.skipHorizontalWhitespaceAndComments();
    if (!_cursor.match(';')) {
      condition = _parseExpression();
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect(';');
    }
    _cursor.skipHorizontalWhitespaceAndComments();
    if (!_cursor.match(')')) {
      update = _parseExpression();
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect(')');
    }
    _cursor.skipWhitespaceAndComments();
    return _AwkForStatement(
      initializer: initializer,
      condition: condition,
      update: update,
      body: _parseStatement(),
    );
  }

  _AwkPrintStatement _parsePrintStatement() {
    _cursor.skipHorizontalWhitespaceAndComments();
    if (_cursor.isAtEnd ||
        _cursor.peek == '}' ||
        _cursor.peek == ';' ||
        _cursor.peek == '\n') {
      return const _AwkPrintStatement(<_AwkExpression>[]);
    }
    if (_cursor.peek == '>' || _cursor.peek == '|') {
      return _AwkPrintStatement(
        const <_AwkExpression>[],
        redirect: _parseOptionalOutputRedirect(),
      );
    }

    _outputRedirectDepth += 1;
    try {
      final List<_AwkExpression> arguments = <_AwkExpression>[
        _parseExpression(),
      ];
      while (true) {
        _cursor.skipHorizontalWhitespaceAndComments();
        if (!_cursor.match(',')) {
          break;
        }
        _cursor.skipHorizontalWhitespaceAndComments();
        arguments.add(_parseExpression());
      }
      final _AwkOutputRedirect? redirect = _parseOptionalOutputRedirect();
      return _AwkPrintStatement(arguments, redirect: redirect);
    } finally {
      _outputRedirectDepth -= 1;
    }
  }

  _AwkAssignmentTarget? _tryParseAssignmentTarget() {
    final int start = _cursor.index;
    if (_cursor.match(r'$')) {
      try {
        return _AwkFieldTarget(_parseFieldIndexExpression());
      } on DashAwkParseException {
        _cursor.index = start;
        return null;
      }
    }

    if (!_cursor.peekIsIdentifierStart) {
      return null;
    }

    final String name = _readName(context: 'assignment target');
    _cursor.skipHorizontalWhitespaceAndComments();
    if (_cursor.match('[')) {
      final List<_AwkExpression> indices = _parseSubscriptExpressions();
      return _AwkArrayTarget(name: name, indices: indices);
    }
    return _AwkVariableTarget(name);
  }

  _AwkExpression _parseExpression() {
    return _parseAssignmentExpression();
  }

  _AwkExpression _parseAssignmentExpression() {
    final _AwkExpression expression = _parseConditional();
    _cursor.skipHorizontalWhitespaceAndComments();
    final String? operator = _cursor.matchAssignmentOperator();
    if (operator == null) {
      return expression;
    }
    final _AwkAssignmentTarget target = _expressionToAssignmentTarget(
      expression,
    );
    _cursor.skipHorizontalWhitespaceAndComments();
    return _AwkAssignmentExpression(
      target: target,
      operator: operator,
      value: _parseAssignmentExpression(),
    );
  }

  _AwkExpression _parseConditional() {
    final _AwkExpression expression = _parsePipeGetlineExpression();
    _cursor.skipHorizontalWhitespaceAndComments();
    if (!_cursor.match('?')) {
      return expression;
    }
    _cursor.skipHorizontalWhitespaceAndComments();
    final _AwkExpression whenTrue = _parseAssignmentExpression();
    _cursor.skipHorizontalWhitespaceAndComments();
    _cursor.expect(':');
    _cursor.skipHorizontalWhitespaceAndComments();
    return _AwkConditionalExpression(
      condition: expression,
      whenTrue: whenTrue,
      whenFalse: _parseConditional(),
    );
  }

  _AwkExpression _parsePipeGetlineExpression() {
    _AwkExpression expression = _parseLogicalOr();
    while (true) {
      final int checkpoint = _cursor.index;
      _cursor.skipHorizontalWhitespaceAndComments();
      if (!_cursor.match('|')) {
        _cursor.index = checkpoint;
        break;
      }
      _cursor.skipHorizontalWhitespaceAndComments();
      if (!_cursor.peekKeyword('getline')) {
        _cursor.index = checkpoint;
        break;
      }
      _cursor.consumeKeyword('getline');
      _cursor.skipHorizontalWhitespaceAndComments();
      _AwkAssignmentTarget? target;
      if (!_cursor.isAtEnd &&
          _cursor.peek != '}' &&
          _cursor.peek != ';' &&
          _cursor.peek != '\n') {
        final int targetStart = _cursor.index;
        target = _tryParseAssignmentTarget();
        if (target == null) {
          _cursor.index = targetStart;
        }
      }
      expression = _AwkGetlineExpression(
        target: target,
        source: expression,
        sourceMode: _AwkGetlineSourceMode.pipe,
      );
    }
    return expression;
  }

  _AwkExpression _parseLogicalOr() {
    _AwkExpression expression = _parseLogicalAnd();
    while (true) {
      _cursor.skipHorizontalWhitespaceAndComments();
      if (!_cursor.matchString('||')) {
        break;
      }
      _cursor.skipHorizontalWhitespaceAndComments();
      expression = _AwkBinaryExpression(
        operator: '||',
        left: expression,
        right: _parseLogicalAnd(),
      );
    }
    return expression;
  }

  _AwkExpression _parseLogicalAnd() {
    _AwkExpression expression = _parseComparison();
    while (true) {
      _cursor.skipHorizontalWhitespaceAndComments();
      if (!_cursor.matchString('&&')) {
        break;
      }
      _cursor.skipHorizontalWhitespaceAndComments();
      expression = _AwkBinaryExpression(
        operator: '&&',
        left: expression,
        right: _parseComparison(),
      );
    }
    return expression;
  }

  _AwkExpression _parseComparison() {
    _AwkExpression expression =
        _tryParseParenthesizedMembershipElement() ?? _parseConcatenation();
    while (true) {
      _cursor.skipHorizontalWhitespaceAndComments();
      if (_outputRedirectDepth > 0 &&
          _expressionNestingDepth == 0 &&
          _cursor.peek == '>') {
        break;
      }
      if (_cursor.peekKeyword('in')) {
        _cursor.consumeKeyword('in');
        _cursor.skipHorizontalWhitespaceAndComments();
        expression = _AwkInExpression(
          element: expression,
          arrayName: _readName(
            context: 'array name',
            disallowBuiltinFunctions: true,
          ),
        );
        continue;
      }
      final String? operator = _cursor.matchOneOf(<String>[
        '!~',
        '==',
        '!=',
        '<=',
        '>=',
        '~',
        '<',
        '>',
      ]);
      if (operator == null) {
        break;
      }
      _cursor.skipHorizontalWhitespaceAndComments();
      expression = _AwkBinaryExpression(
        operator: operator,
        left: expression,
        right: _parseConcatenation(),
      );
    }
    return expression;
  }

  _AwkExpression? _tryParseParenthesizedMembershipElement() {
    if (_cursor.peek != '(') {
      return null;
    }

    final int start = _cursor.index;
    _cursor.index += 1;
    _expressionNestingDepth += 1;
    try {
      _cursor.skipHorizontalWhitespaceAndComments();
      final List<_AwkExpression> elements = <_AwkExpression>[
        _parseExpression(),
      ];
      _cursor.skipHorizontalWhitespaceAndComments();
      if (!_cursor.match(',')) {
        _cursor.index = start;
        return null;
      }
      do {
        _cursor.skipHorizontalWhitespaceAndComments();
        elements.add(_parseExpression());
        _cursor.skipHorizontalWhitespaceAndComments();
      } while (_cursor.match(','));
      _cursor.expect(')');
      _cursor.skipHorizontalWhitespaceAndComments();
      if (!_cursor.peekKeyword('in')) {
        _cursor.index = start;
        return null;
      }
      return _AwkTupleExpression(elements);
    } finally {
      _expressionNestingDepth -= 1;
    }
  }

  _AwkExpression _parseConcatenation() {
    final List<_AwkExpression> parts = <_AwkExpression>[_parseAdditive()];
    while (true) {
      final int beforeWhitespace = _cursor.index;
      _cursor.skipHorizontalWhitespaceAndComments();
      if (!_cursor.atConcatenationStart) {
        _cursor.index = beforeWhitespace;
        break;
      }
      parts.add(_parseAdditive());
    }
    return parts.length == 1 ? parts.single : _AwkConcatenation(parts);
  }

  _AwkExpression _parseAdditive() {
    _AwkExpression expression = _parseMultiplicative();
    while (true) {
      _cursor.skipHorizontalWhitespaceAndComments();
      final String? operator = _cursor.matchOneOf(<String>['+', '-']);
      if (operator == null) {
        break;
      }
      _cursor.skipHorizontalWhitespaceAndComments();
      expression = _AwkBinaryExpression(
        operator: operator,
        left: expression,
        right: _parseMultiplicative(),
      );
    }
    return expression;
  }

  _AwkExpression _parseMultiplicative() {
    _AwkExpression expression = _parseUnary();
    while (true) {
      _cursor.skipHorizontalWhitespaceAndComments();
      final String? operator = _cursor.matchOneOf(<String>['*', '/', '%']);
      if (operator == null) {
        break;
      }
      _cursor.skipHorizontalWhitespaceAndComments();
      expression = _AwkBinaryExpression(
        operator: operator,
        left: expression,
        right: _parseUnary(),
      );
    }
    return expression;
  }

  _AwkExpression _parseUnary() {
    _cursor.skipHorizontalWhitespaceAndComments();
    final String? updateOperator = _cursor.matchOneOf(<String>['++', '--']);
    if (updateOperator != null) {
      _cursor.skipHorizontalWhitespaceAndComments();
      return _AwkUpdateExpression(
        target: _parseUpdateTarget(),
        operator: updateOperator,
        isPrefix: true,
      );
    }
    final String? operator = _cursor.matchOneOf(<String>['!', '+', '-']);
    if (operator != null) {
      _cursor.skipHorizontalWhitespaceAndComments();
      return _AwkUnaryExpression(operator: operator, operand: _parseUnary());
    }
    return _parsePower();
  }

  _AwkExpression _parsePower() {
    final _AwkExpression expression = _parsePostfix();
    _cursor.skipHorizontalWhitespaceAndComments();
    if (!_cursor.match('^')) {
      return expression;
    }
    _cursor.skipHorizontalWhitespaceAndComments();
    return _AwkBinaryExpression(
      operator: '^',
      left: expression,
      right: _parsePower(),
    );
  }

  _AwkExpression _parsePostfix() {
    final _AwkExpression expression = _parsePrimary();
    _cursor.skipHorizontalWhitespaceAndComments();
    final String? operator = _cursor.matchOneOf(<String>['++', '--']);
    if (operator == null) {
      return expression;
    }
    return _AwkUpdateExpression(
      target: _expressionToAssignmentTarget(expression),
      operator: operator,
      isPrefix: false,
    );
  }

  _AwkExpression _parsePrimary() {
    _cursor.skipHorizontalWhitespaceAndComments();
    if (_cursor.match('(')) {
      _expressionNestingDepth += 1;
      try {
        final _AwkExpression expression = _parseExpression();
        _cursor.skipHorizontalWhitespaceAndComments();
        _cursor.expect(')');
        return expression;
      } finally {
        _expressionNestingDepth -= 1;
      }
    }
    if (_cursor.match(r'$')) {
      return _AwkFieldReference(_parseFieldIndexExpression());
    }
    if (_cursor.peekKeyword('getline')) {
      _cursor.consumeKeyword('getline');
      _cursor.skipHorizontalWhitespaceAndComments();
      _AwkAssignmentTarget? target;
      if (!_cursor.isAtEnd &&
          _cursor.peek != '}' &&
          _cursor.peek != ';' &&
          _cursor.peek != '\n' &&
          _cursor.peek != '<') {
        final int targetStart = _cursor.index;
        target = _tryParseAssignmentTarget();
        if (target == null) {
          _cursor.index = targetStart;
        }
      }
      _cursor.skipHorizontalWhitespaceAndComments();
      _AwkExpression? source;
      if (_cursor.match('<')) {
        _cursor.skipHorizontalWhitespaceAndComments();
        source = _parseExpression();
      }
      return _AwkGetlineExpression(
        target: target,
        source: source,
        sourceMode: source == null
            ? _AwkGetlineSourceMode.currentInput
            : _AwkGetlineSourceMode.file,
      );
    }
    if (_cursor.peek == '"') {
      return _AwkStringLiteral(_cursor.readStringLiteral());
    }
    if (_cursor.peek == '/') {
      _cursor.index += 1;
      final String source = _cursor.readDelimited('/');
      return _AwkRegexLiteral(source, _compileAwkPattern(source));
    }
    if (_cursor.peek == '-' && _cursor.peekNextIsDigit) {
      return _AwkNumberLiteral(_cursor.readNumberLiteral());
    }
    if (_cursor.peekIsDigit) {
      return _AwkNumberLiteral(_cursor.readNumberLiteral());
    }
    if (_cursor.peekIsIdentifierStart) {
      final String name = _readName(context: 'identifier');
      _cursor.skipHorizontalWhitespaceAndComments();
      if (_cursor.match('(')) {
        final List<_AwkExpression> arguments = _parseArgumentList();
        return _AwkCallExpression(name: name, arguments: arguments);
      }
      if (_cursor.match('[')) {
        return _AwkArrayReference(
          name: name,
          indices: _parseSubscriptExpressions(),
        );
      }
      return _AwkVariableReference(name);
    }
    throw DashAwkParseException(
      'unsupported expression near `${_cursor.remainingSnippet()}`',
    );
  }

  _AwkAssignmentTarget _parseUpdateTarget() {
    if (_cursor.match(r'$')) {
      return _AwkFieldTarget(_parseFieldIndexExpression());
    }
    final String name = _readName(
      context: 'assignment target',
      disallowBuiltinFunctions: true,
    );
    _cursor.skipHorizontalWhitespaceAndComments();
    if (_cursor.match('[')) {
      return _AwkArrayTarget(name: name, indices: _parseSubscriptExpressions());
    }
    return _AwkVariableTarget(name);
  }

  List<_AwkExpression> _parseArgumentList() {
    final List<_AwkExpression> arguments = <_AwkExpression>[];
    _cursor.skipHorizontalWhitespaceAndComments();
    if (_cursor.match(')')) {
      return arguments;
    }
    while (true) {
      arguments.add(_parseExpression());
      _cursor.skipHorizontalWhitespaceAndComments();
      if (_cursor.match(')')) {
        return arguments;
      }
      _cursor.expect(',');
      _cursor.skipHorizontalWhitespaceAndComments();
    }
  }

  List<_AwkExpression> _parseSubscriptExpressions() {
    final List<_AwkExpression> indices = <_AwkExpression>[];
    _cursor.skipHorizontalWhitespaceAndComments();
    if (_cursor.match(']')) {
      throw const DashAwkParseException('empty array subscript');
    }
    while (true) {
      indices.add(_parseExpression());
      _cursor.skipHorizontalWhitespaceAndComments();
      if (_cursor.match(']')) {
        return indices;
      }
      _cursor.expect(',');
      _cursor.skipHorizontalWhitespaceAndComments();
    }
  }

  _AwkExpression _parseFieldIndexExpression() {
    _cursor.skipHorizontalWhitespaceAndComments();
    if (_cursor.match('(')) {
      final _AwkExpression expression = _parseExpression();
      _cursor.skipHorizontalWhitespaceAndComments();
      _cursor.expect(')');
      return expression;
    }
    if (_cursor.peek == '"') {
      return _AwkStringLiteral(_cursor.readStringLiteral());
    }
    if (_cursor.peek == '-' && _cursor.peekNextIsDigit) {
      return _AwkNumberLiteral(_cursor.readNumberLiteral());
    }
    if (_cursor.peekIsDigit) {
      return _AwkNumberLiteral(_cursor.readNumberLiteral());
    }
    if (_cursor.peekIsIdentifierStart) {
      return _AwkVariableReference(_readName(context: 'field reference'));
    }
    throw DashAwkParseException(
      'unsupported field reference near `${_cursor.remainingSnippet()}`',
    );
  }

  void _requireRuleBoundary() {
    final int beforeWhitespace = _cursor.index;
    _cursor.skipHorizontalWhitespaceAndComments();
    if (!_cursor.isAtEnd &&
        _cursor.peek != ';' &&
        _cursor.peek != '\n' &&
        _cursor.peek != '}') {
      _cursor.index = beforeWhitespace;
      throw DashAwkParseException(
        'unexpected text after rule near `${_cursor.remainingSnippet()}`',
      );
    }
  }

  RegExp _compileAwkPattern(String source) {
    try {
      return RegExp(_translateAwkEreToDartPattern(source));
    } on FormatException catch (error) {
      throw DashAwkParseException(
        'invalid regular expression: ${error.message}',
      );
    }
  }

  _AwkOutputRedirect? _parseOptionalOutputRedirect() {
    _cursor.skipHorizontalWhitespaceAndComments();
    final String? operator = _cursor.matchOneOf(<String>['>>', '>', '|']);
    if (operator == null) {
      return null;
    }
    _cursor.skipHorizontalWhitespaceAndComments();
    return _AwkOutputRedirect(
      mode: switch (operator) {
        '>>' => _AwkOutputRedirectMode.append,
        '|' => _AwkOutputRedirectMode.pipe,
        _ => _AwkOutputRedirectMode.overwrite,
      },
      target: _parseExpression(),
    );
  }

  _AwkAssignmentTarget _expressionToAssignmentTarget(
    _AwkExpression expression,
  ) {
    return switch (expression) {
      _AwkVariableReference(name: final String name) =>
        _validatedAssignmentTarget(_AwkVariableTarget(name)),
      _AwkFieldReference(
        indexExpression: final _AwkExpression indexExpression,
      ) =>
        _AwkFieldTarget(indexExpression),
      _AwkArrayReference(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ) =>
        _validatedAssignmentTarget(
          _AwkArrayTarget(name: name, indices: indices),
        ),
      _ => throw DashAwkParseException(
        'invalid assignment target near `${_cursor.remainingSnippet()}`',
      ),
    };
  }

  _AwkAssignmentTarget _validatedAssignmentTarget(_AwkAssignmentTarget target) {
    switch (target) {
      case _AwkVariableTarget(name: final String name):
        _ensureAllowedName(
          name,
          context: 'assignment target',
          disallowBuiltinFunctions: true,
        );
      case _AwkArrayTarget(name: final String name):
        _ensureAllowedName(
          name,
          context: 'assignment target',
          disallowBuiltinFunctions: true,
        );
      case _AwkFieldTarget():
        break;
    }
    return target;
  }

  T _withRuleContext<T>(_AwkRuleKind kind, T Function() body) {
    final _AwkRuleKind? previous = _currentRuleKind;
    _currentRuleKind = kind;
    try {
      return body();
    } finally {
      _currentRuleKind = previous;
    }
  }

  T _withFunctionContext<T>(T Function() body) {
    _functionDepth += 1;
    try {
      return body();
    } finally {
      _functionDepth -= 1;
    }
  }

  String _readName({
    required String context,
    bool disallowSpecialVariables = false,
    bool disallowBuiltinFunctions = false,
  }) {
    final String name = _cursor.readIdentifier();
    _ensureAllowedName(
      name,
      context: context,
      disallowSpecialVariables: disallowSpecialVariables,
      disallowBuiltinFunctions: disallowBuiltinFunctions,
    );
    return name;
  }

  void _ensureAllowedName(
    String name, {
    required String context,
    bool disallowSpecialVariables = false,
    bool disallowBuiltinFunctions = false,
  }) {
    if (_isAwkReservedKeyword(name)) {
      throw DashAwkParseException(
        'reserved word `$name` cannot be used as $context',
      );
    }
    if (disallowSpecialVariables && _isAwkSpecialVariableName(name)) {
      throw DashAwkParseException(
        'special variable `$name` cannot be used as $context',
      );
    }
    if (disallowBuiltinFunctions && _isAwkBuiltinFunctionName(name)) {
      throw DashAwkParseException(
        'builtin function `$name` cannot be used as $context',
      );
    }
  }

  void _ensureNextAllowed(String keyword) {
    if (_functionDepth > 0) {
      throw DashAwkParseException('$keyword is not valid inside a function');
    }
    if (_currentRuleKind == _AwkRuleKind.begin ||
        _currentRuleKind == _AwkRuleKind.end) {
      throw DashAwkParseException(
        '$keyword is only valid while processing input records',
      );
    }
  }

  void _ensureReturnAllowed() {
    if (_functionDepth == 0) {
      throw const DashAwkParseException(
        'return is only valid inside a function',
      );
    }
  }
}

final class _AwkCursor {
  _AwkCursor(this.source);

  final String source;
  int index = 0;

  bool get isAtEnd => index >= source.length;

  String get peek => source[index];

  bool get peekIsDigit => !isAtEnd && _isDigit(source[index]);

  bool get peekNextIsDigit =>
      index + 1 < source.length && _isDigit(source[index + 1]);

  bool get peekIsIdentifierStart =>
      !isAtEnd && _isIdentifierStart(source[index]);

  bool get atConcatenationStart =>
      !isAtEnd &&
      !peekKeyword('in') &&
      (peek == r'$' ||
          peek == '"' ||
          peek == '(' ||
          peek == '/' ||
          peekIsDigit ||
          peekIsIdentifierStart);

  bool match(String value) {
    if (isAtEnd || source[index] != value) {
      return false;
    }
    index += 1;
    return true;
  }

  bool matchString(String value) {
    if (!source.startsWith(value, index)) {
      return false;
    }
    index += value.length;
    return true;
  }

  String? matchOneOf(List<String> values) {
    for (final String value in values) {
      if (matchString(value)) {
        return value;
      }
    }
    return null;
  }

  String? matchAssignmentOperator() {
    const List<String> operators = <String>[
      '^=',
      '+=',
      '-=',
      '*=',
      '/=',
      '%=',
      '=',
    ];
    for (final String operator in operators) {
      if (!source.startsWith(operator, index)) {
        continue;
      }
      if (operator == '=' && source.startsWith('==', index)) {
        return null;
      }
      index += operator.length;
      return operator;
    }
    return null;
  }

  void expect(String character) {
    if (!match(character)) {
      throw DashAwkParseException('expected $character');
    }
  }

  void consumeKeyword(String keyword) {
    if (!peekKeyword(keyword)) {
      throw DashAwkParseException('expected $keyword');
    }
    index += keyword.length;
  }

  bool peekKeyword(String keyword) {
    if (!source.startsWith(keyword, index)) {
      return false;
    }
    final int end = index + keyword.length;
    if (end < source.length && _isIdentifierPart(source[end])) {
      return false;
    }
    if (index > 0 && _isIdentifierPart(source[index - 1])) {
      return false;
    }
    return true;
  }

  void skipHorizontalWhitespaceAndComments() {
    while (!isAtEnd) {
      if (_matchLineContinuation()) {
        continue;
      }
      final String character = source[index];
      if (character == ' ' || character == '\t' || character == '\r') {
        index += 1;
        continue;
      }
      if (character == '#') {
        while (!isAtEnd && source[index] != '\n') {
          index += 1;
        }
        continue;
      }
      break;
    }
  }

  void skipRuleSeparators() {
    while (!isAtEnd) {
      if (_matchLineContinuation()) {
        continue;
      }
      final String character = source[index];
      if (character == ' ' ||
          character == '\t' ||
          character == '\r' ||
          character == '\n' ||
          character == ';') {
        index += 1;
        continue;
      }
      if (character == '#') {
        while (!isAtEnd && source[index] != '\n') {
          index += 1;
        }
        continue;
      }
      break;
    }
  }

  void skipStatementSeparators() {
    skipRuleSeparators();
  }

  void skipWhitespaceAndComments() {
    while (!isAtEnd) {
      if (_matchLineContinuation()) {
        continue;
      }
      final String character = source[index];
      if (character == ' ' ||
          character == '\t' ||
          character == '\r' ||
          character == '\n') {
        index += 1;
        continue;
      }
      if (character == '#') {
        while (!isAtEnd && source[index] != '\n') {
          index += 1;
        }
        continue;
      }
      break;
    }
  }

  String readIdentifier() {
    if (!peekIsIdentifierStart) {
      throw DashAwkParseException(
        'expected identifier near `${remainingSnippet()}`',
      );
    }
    final StringBuffer buffer = StringBuffer()..write(source[index]);
    index += 1;
    while (!isAtEnd && _isIdentifierPart(source[index])) {
      buffer.write(source[index]);
      index += 1;
    }
    return buffer.toString();
  }

  String readNumberLiteral() {
    final StringBuffer buffer = StringBuffer();
    if (match('-')) {
      buffer.write('-');
    }
    bool sawDot = false;
    bool sawExponent = false;
    while (!isAtEnd) {
      final String character = source[index];
      if (_isDigit(character)) {
        buffer.write(character);
        index += 1;
        continue;
      }
      if (character == '.' && !sawDot) {
        sawDot = true;
        buffer.write(character);
        index += 1;
        continue;
      }
      if ((character == 'e' || character == 'E') && !sawExponent) {
        final int exponentStart = index;
        final StringBuffer exponentBuffer = StringBuffer()..write(character);
        int lookahead = index + 1;
        if (lookahead < source.length &&
            (source[lookahead] == '+' || source[lookahead] == '-')) {
          exponentBuffer.write(source[lookahead]);
          lookahead += 1;
        }
        if (lookahead < source.length && _isDigit(source[lookahead])) {
          while (lookahead < source.length && _isDigit(source[lookahead])) {
            exponentBuffer.write(source[lookahead]);
            lookahead += 1;
          }
          buffer.write(exponentBuffer.toString());
          index = lookahead;
          sawExponent = true;
          continue;
        }
        index = exponentStart;
      }
      break;
    }
    return buffer.toString();
  }

  String readStringLiteral() {
    if (!match('"')) {
      throw const DashAwkParseException('expected string literal');
    }
    final StringBuffer buffer = StringBuffer();
    while (!isAtEnd) {
      final String character = source[index];
      index += 1;
      if (character == r'\') {
        buffer.write(_readEscapedStringCharacter());
        continue;
      }
      if (character == '"') {
        return buffer.toString();
      }
      buffer.write(character);
    }
    throw const DashAwkParseException('unterminated string literal');
  }

  String readDelimited(String delimiter) {
    final StringBuffer buffer = StringBuffer();
    while (!isAtEnd) {
      final String character = source[index];
      index += 1;
      if (character == r'\') {
        buffer.write(_readEscapedRegexCharacter(delimiter));
        continue;
      }
      if (character == delimiter) {
        return buffer.toString();
      }
      if (character == '\n') {
        throw DashAwkParseException(
          'unterminated $delimiter-delimited literal',
        );
      }
      buffer.write(character);
    }
    throw DashAwkParseException('unterminated $delimiter-delimited literal');
  }

  String remainingSnippet() {
    final int end = (index + 24).clamp(0, source.length);
    return source.substring(index, end).replaceAll('\n', r'\n');
  }

  bool _matchLineContinuation() {
    if (index + 1 >= source.length ||
        source[index] != r'\' ||
        source[index + 1] != '\n') {
      return false;
    }
    index += 2;
    return true;
  }

  String _readEscapedStringCharacter() {
    if (isAtEnd) {
      return r'\';
    }
    final String character = source[index];
    index += 1;
    if (character == '\n') {
      return '';
    }
    if (_isOctalDigit(character)) {
      return _readOctalEscape(character);
    }
    return switch (character) {
      'a' => '\x07',
      'b' => '\b',
      'f' => '\f',
      'n' => '\n',
      'r' => '\r',
      't' => '\t',
      'v' => '\v',
      '"' => '"',
      r'\' => r'\',
      _ => character,
    };
  }

  String _readEscapedRegexCharacter(String delimiter) {
    if (isAtEnd) {
      return r'\';
    }
    final String character = source[index];
    index += 1;
    if (character == '\n') {
      throw DashAwkParseException('unterminated $delimiter-delimited literal');
    }
    if (character == delimiter) {
      return delimiter;
    }
    if (_isOctalDigit(character)) {
      return _readOctalEscape(character);
    }
    switch (character) {
      case 'a':
        return '\x07';
      case 'b':
        return '\b';
      case 'f':
        return '\f';
      case 'n':
        return '\n';
      case 'r':
        return '\r';
      case 't':
        return '\t';
      case 'v':
        return '\v';
      case r'\':
        return r'\\';
      default:
        return '\\$character';
    }
  }

  String _readOctalEscape(String firstDigit) {
    final StringBuffer digits = StringBuffer()..write(firstDigit);
    while (digits.length < 3 && !isAtEnd && _isOctalDigit(source[index])) {
      digits.write(source[index]);
      index += 1;
    }
    return String.fromCharCode(int.parse(digits.toString(), radix: 8));
  }
}

enum _AwkNameKind { scalar, array }

final class _AwkCallSite {
  const _AwkCallSite({required this.calleeName, required this.arguments});

  final String calleeName;
  final List<_AwkExpression> arguments;
}

final class _AwkFunctionUsageSummary {
  const _AwkFunctionUsageSummary({
    required this.parameterNames,
    required this.directArrayParameters,
    required this.callSites,
  });

  final Set<String> parameterNames;
  final Set<String> directArrayParameters;
  final List<_AwkCallSite> callSites;
}

final class _AwkSymbolScope {
  _AwkSymbolScope(this.label);

  final String label;
  final Set<String> scalarNames = <String>{};
  final Set<String> arrayNames = <String>{};

  void register(String name, _AwkNameKind kind) {
    final bool conflicts = switch (kind) {
      _AwkNameKind.scalar => arrayNames.contains(name),
      _AwkNameKind.array => scalarNames.contains(name),
    };
    if (conflicts) {
      throw DashAwkParseException(
        'awk name `$name` is used as both a scalar and an array in $label',
      );
    }

    switch (kind) {
      case _AwkNameKind.scalar:
        scalarNames.add(name);
      case _AwkNameKind.array:
        arrayNames.add(name);
    }
  }

  bool contains(String name) {
    return scalarNames.contains(name) || arrayNames.contains(name);
  }
}

final class _AwkSemanticAnalyzer {
  _AwkSemanticAnalyzer({
    required this.functions,
    required this.beginRules,
    required this.mainRules,
    required this.endRules,
  });

  final Map<String, _AwkFunctionDefinition> functions;
  final List<_AwkRule> beginRules;
  final List<_AwkRule> mainRules;
  final List<_AwkRule> endRules;

  late final Set<String> _functionNames = functions.keys.toSet();

  Map<String, _AwkFunctionDefinition> analyze() {
    final Map<String, _AwkFunctionUsageSummary> summaries =
        <String, _AwkFunctionUsageSummary>{
          for (final MapEntry<String, _AwkFunctionDefinition> entry
              in functions.entries)
            entry.key: _summarizeFunction(entry.value),
        };
    final Map<String, Set<String>> arrayParameters = _inferArrayParameters(
      summaries,
    );

    for (final _AwkFunctionDefinition function in functions.values) {
      for (final String parameter in function.parameters) {
        if (_functionNames.contains(parameter)) {
          throw DashAwkParseException(
            'function parameter `$parameter` conflicts with function name `$parameter`',
          );
        }
      }
    }

    final _AwkSymbolScope globalScope = _AwkSymbolScope('global awk scope');
    for (final _AwkRule rule in <_AwkRule>[
      ...beginRules,
      ...mainRules,
      ...endRules,
    ]) {
      _analyzeRule(
        rule,
        parameterNames: const <String>{},
        localScope: null,
        globalScope: globalScope,
        arrayParameters: arrayParameters,
      );
    }

    for (final _AwkFunctionDefinition function in functions.values) {
      final _AwkSymbolScope localScope = _AwkSymbolScope(
        'awk function `${function.name}`',
      );
      _analyzeStatement(
        function.body,
        parameterNames: function.parameters.toSet(),
        localScope: localScope,
        globalScope: globalScope,
        arrayParameters: arrayParameters,
      );
    }

    for (final String functionName in _functionNames) {
      if (globalScope.contains(functionName)) {
        throw DashAwkParseException(
          'global awk variable `$functionName` conflicts with function name `$functionName`',
        );
      }
    }

    return <String, _AwkFunctionDefinition>{
      for (final MapEntry<String, _AwkFunctionDefinition> entry
          in functions.entries)
        entry.key: entry.value.withArrayParameters(
          arrayParameters[entry.key] ?? const <String>{},
        ),
    };
  }

  _AwkFunctionUsageSummary _summarizeFunction(_AwkFunctionDefinition function) {
    final Set<String> parameterNames = function.parameters.toSet();
    final Set<String> directArrayParameters = <String>{};
    final List<_AwkCallSite> callSites = <_AwkCallSite>[];
    _collectDirectArrayUsageFromStatement(
      function.body,
      parameterNames: parameterNames,
      directArrayParameters: directArrayParameters,
      callSites: callSites,
    );
    return _AwkFunctionUsageSummary(
      parameterNames: parameterNames,
      directArrayParameters: directArrayParameters,
      callSites: callSites,
    );
  }

  Map<String, Set<String>> _inferArrayParameters(
    Map<String, _AwkFunctionUsageSummary> summaries,
  ) {
    final Map<String, Set<String>> arrayParameters = <String, Set<String>>{
      for (final MapEntry<String, _AwkFunctionUsageSummary> entry
          in summaries.entries)
        entry.key: <String>{...entry.value.directArrayParameters},
    };

    bool changed = true;
    while (changed) {
      changed = false;
      for (final MapEntry<String, _AwkFunctionUsageSummary> entry
          in summaries.entries) {
        final _AwkFunctionUsageSummary summary = entry.value;
        final Set<String> callerArrays = arrayParameters[entry.key]!;
        for (final _AwkCallSite callSite in summary.callSites) {
          final _AwkFunctionDefinition? callee = functions[callSite.calleeName];
          if (callee == null) {
            continue;
          }
          final Set<String> calleeArrays = arrayParameters[callee.name]!;
          final int count = math.min(
            callSite.arguments.length,
            callee.parameters.length,
          );
          for (int index = 0; index < count; index += 1) {
            if (!calleeArrays.contains(callee.parameters[index])) {
              continue;
            }
            final _AwkExpression argument = callSite.arguments[index];
            if (argument case _AwkVariableReference(name: final String name)) {
              if (summary.parameterNames.contains(name) &&
                  callerArrays.add(name)) {
                changed = true;
              }
            }
          }
        }
      }
    }

    return arrayParameters;
  }

  void _collectDirectArrayUsageFromStatement(
    _AwkStatement statement, {
    required Set<String> parameterNames,
    required Set<String> directArrayParameters,
    required List<_AwkCallSite> callSites,
  }) {
    switch (statement) {
      case _AwkBlockStatement(statements: final List<_AwkStatement> statements):
        for (final _AwkStatement child in statements) {
          _collectDirectArrayUsageFromStatement(
            child,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkPrintStatement(
        arguments: final List<_AwkExpression> arguments,
        redirect: final _AwkOutputRedirect? redirect,
      ):
        for (final _AwkExpression argument in arguments) {
          _collectDirectArrayUsageFromExpression(
            argument,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
        if (redirect != null) {
          _collectDirectArrayUsageFromExpression(
            redirect.target,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkPrintfStatement(
        format: final _AwkExpression format,
        arguments: final List<_AwkExpression> arguments,
        redirect: final _AwkOutputRedirect? redirect,
      ):
        _collectDirectArrayUsageFromExpression(
          format,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        for (final _AwkExpression argument in arguments) {
          _collectDirectArrayUsageFromExpression(
            argument,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
        if (redirect != null) {
          _collectDirectArrayUsageFromExpression(
            redirect.target,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkAssignmentStatement(
        target: final _AwkAssignmentTarget target,
        value: final _AwkExpression value,
      ):
        _collectDirectArrayUsageFromTarget(
          target,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        _collectDirectArrayUsageFromExpression(
          value,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkIfStatement(
        condition: final _AwkExpression condition,
        thenBranch: final _AwkStatement thenBranch,
        elseBranch: final _AwkStatement? elseBranch,
      ):
        _collectDirectArrayUsageFromExpression(
          condition,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        _collectDirectArrayUsageFromStatement(
          thenBranch,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        if (elseBranch != null) {
          _collectDirectArrayUsageFromStatement(
            elseBranch,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkWhileStatement(
        condition: final _AwkExpression condition,
        body: final _AwkStatement body,
      ):
        _collectDirectArrayUsageFromExpression(
          condition,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        _collectDirectArrayUsageFromStatement(
          body,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkDoWhileStatement(
        body: final _AwkStatement body,
        condition: final _AwkExpression condition,
      ):
        _collectDirectArrayUsageFromStatement(
          body,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        _collectDirectArrayUsageFromExpression(
          condition,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkForStatement(
        initializer: final _AwkExpression? initializer,
        condition: final _AwkExpression? condition,
        update: final _AwkExpression? update,
        body: final _AwkStatement body,
      ):
        if (initializer != null) {
          _collectDirectArrayUsageFromExpression(
            initializer,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
        if (condition != null) {
          _collectDirectArrayUsageFromExpression(
            condition,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
        if (update != null) {
          _collectDirectArrayUsageFromExpression(
            update,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
        _collectDirectArrayUsageFromStatement(
          body,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkForInStatement(
        variableName: _,
        arrayName: final String arrayName,
        body: final _AwkStatement body,
      ):
        if (parameterNames.contains(arrayName)) {
          directArrayParameters.add(arrayName);
        }
        _collectDirectArrayUsageFromStatement(
          body,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkDeleteStatement(
        name: final String name,
        indices: final List<_AwkExpression>? indices,
      ):
        if (parameterNames.contains(name)) {
          directArrayParameters.add(name);
        }
        if (indices != null) {
          for (final _AwkExpression index in indices) {
            _collectDirectArrayUsageFromExpression(
              index,
              parameterNames: parameterNames,
              directArrayParameters: directArrayParameters,
              callSites: callSites,
            );
          }
        }
      case _AwkReturnStatement(value: final _AwkExpression? value)
          when value != null:
        _collectDirectArrayUsageFromExpression(
          value,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkExitStatement(value: final _AwkExpression? value)
          when value != null:
        _collectDirectArrayUsageFromExpression(
          value,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkExpressionStatement(expression: final _AwkExpression expression):
        _collectDirectArrayUsageFromExpression(
          expression,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkNextStatement() ||
          _AwkNextFileStatement() ||
          _AwkBreakStatement() ||
          _AwkContinueStatement():
        return;
      case _AwkReturnStatement() || _AwkExitStatement():
        return;
    }
  }

  void _collectDirectArrayUsageFromTarget(
    _AwkAssignmentTarget target, {
    required Set<String> parameterNames,
    required Set<String> directArrayParameters,
    required List<_AwkCallSite> callSites,
  }) {
    switch (target) {
      case _AwkVariableTarget():
        return;
      case _AwkFieldTarget(
        indexExpression: final _AwkExpression indexExpression,
      ):
        _collectDirectArrayUsageFromExpression(
          indexExpression,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkArrayTarget(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ):
        if (parameterNames.contains(name)) {
          directArrayParameters.add(name);
        }
        for (final _AwkExpression index in indices) {
          _collectDirectArrayUsageFromExpression(
            index,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
    }
  }

  void _collectDirectArrayUsageFromExpression(
    _AwkExpression expression, {
    required Set<String> parameterNames,
    required Set<String> directArrayParameters,
    required List<_AwkCallSite> callSites,
  }) {
    switch (expression) {
      case _AwkStringLiteral() ||
          _AwkNumberLiteral() ||
          _AwkRegexLiteral() ||
          _AwkVariableReference():
        return;
      case _AwkFieldReference(
        indexExpression: final _AwkExpression indexExpression,
      ):
        _collectDirectArrayUsageFromExpression(
          indexExpression,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkArrayReference(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ):
        if (parameterNames.contains(name)) {
          directArrayParameters.add(name);
        }
        for (final _AwkExpression index in indices) {
          _collectDirectArrayUsageFromExpression(
            index,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkCallExpression(
        name: final String name,
        arguments: final List<_AwkExpression> arguments,
      ):
        if (functions.containsKey(name)) {
          callSites.add(_AwkCallSite(calleeName: name, arguments: arguments));
        }
        if (name == 'split' && arguments.length >= 2) {
          _collectDirectArrayUsageFromExpression(
            arguments[0],
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
          final _AwkExpression arrayArgument = arguments[1];
          if (arrayArgument case _AwkVariableReference(
            name: final String arrayName,
          )) {
            if (parameterNames.contains(arrayName)) {
              directArrayParameters.add(arrayName);
            }
          } else {
            _collectDirectArrayUsageFromExpression(
              arrayArgument,
              parameterNames: parameterNames,
              directArrayParameters: directArrayParameters,
              callSites: callSites,
            );
          }
          for (final _AwkExpression argument in arguments.skip(2)) {
            _collectDirectArrayUsageFromExpression(
              argument,
              parameterNames: parameterNames,
              directArrayParameters: directArrayParameters,
              callSites: callSites,
            );
          }
          return;
        }
        if (name == 'match' && arguments.length >= 3) {
          _collectDirectArrayUsageFromExpression(
            arguments[0],
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
          _collectDirectArrayUsageFromExpression(
            arguments[1],
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
          final _AwkExpression arrayArgument = arguments[2];
          if (arrayArgument case _AwkVariableReference(
            name: final String arrayName,
          )) {
            if (parameterNames.contains(arrayName)) {
              directArrayParameters.add(arrayName);
            }
          } else {
            _collectDirectArrayUsageFromExpression(
              arrayArgument,
              parameterNames: parameterNames,
              directArrayParameters: directArrayParameters,
              callSites: callSites,
            );
          }
          for (final _AwkExpression argument in arguments.skip(3)) {
            _collectDirectArrayUsageFromExpression(
              argument,
              parameterNames: parameterNames,
              directArrayParameters: directArrayParameters,
              callSites: callSites,
            );
          }
          return;
        }
        for (final _AwkExpression argument in arguments) {
          _collectDirectArrayUsageFromExpression(
            argument,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkUnaryExpression(operand: final _AwkExpression operand):
        _collectDirectArrayUsageFromExpression(
          operand,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkBinaryExpression(
        left: final _AwkExpression left,
        right: final _AwkExpression right,
      ):
        _collectDirectArrayUsageFromExpression(
          left,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        _collectDirectArrayUsageFromExpression(
          right,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkConditionalExpression(
        condition: final _AwkExpression condition,
        whenTrue: final _AwkExpression whenTrue,
        whenFalse: final _AwkExpression whenFalse,
      ):
        _collectDirectArrayUsageFromExpression(
          condition,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        _collectDirectArrayUsageFromExpression(
          whenTrue,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        _collectDirectArrayUsageFromExpression(
          whenFalse,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkTupleExpression(elements: final List<_AwkExpression> elements):
        for (final _AwkExpression element in elements) {
          _collectDirectArrayUsageFromExpression(
            element,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkInExpression(
        element: final _AwkExpression element,
        arrayName: final String arrayName,
      ):
        _collectDirectArrayUsageFromExpression(
          element,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        if (parameterNames.contains(arrayName)) {
          directArrayParameters.add(arrayName);
        }
      case _AwkAssignmentExpression(
        target: final _AwkAssignmentTarget target,
        value: final _AwkExpression value,
      ):
        _collectDirectArrayUsageFromTarget(
          target,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
        _collectDirectArrayUsageFromExpression(
          value,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
      case _AwkGetlineExpression(
        target: final _AwkAssignmentTarget? target,
        source: final _AwkExpression? source,
      ):
        if (target != null) {
          _collectDirectArrayUsageFromTarget(
            target,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
        if (source != null) {
          _collectDirectArrayUsageFromExpression(
            source,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkConcatenation(parts: final List<_AwkExpression> parts):
        for (final _AwkExpression part in parts) {
          _collectDirectArrayUsageFromExpression(
            part,
            parameterNames: parameterNames,
            directArrayParameters: directArrayParameters,
            callSites: callSites,
          );
        }
      case _AwkUpdateExpression(target: final _AwkAssignmentTarget target):
        _collectDirectArrayUsageFromTarget(
          target,
          parameterNames: parameterNames,
          directArrayParameters: directArrayParameters,
          callSites: callSites,
        );
    }
  }

  void _analyzeRule(
    _AwkRule rule, {
    required Set<String> parameterNames,
    required _AwkSymbolScope? localScope,
    required _AwkSymbolScope globalScope,
    required Map<String, Set<String>> arrayParameters,
  }) {
    final _AwkRulePattern? pattern = rule.pattern;
    if (pattern case _AwkExpressionRulePattern(
      expression: final _AwkExpression expression,
    )) {
      _analyzeExpression(
        expression,
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
        arrayParameters: arrayParameters,
      );
    } else if (pattern case _AwkRangeRulePattern(
      start: final _AwkExpression start,
      end: final _AwkExpression end,
    )) {
      _analyzeExpression(
        start,
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
        arrayParameters: arrayParameters,
      );
      _analyzeExpression(
        end,
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
        arrayParameters: arrayParameters,
      );
    }
    final _AwkAction? action = rule.action;
    if (action != null) {
      for (final _AwkStatement statement in action.statements) {
        _analyzeStatement(
          statement,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      }
    }
  }

  void _analyzeStatement(
    _AwkStatement statement, {
    required Set<String> parameterNames,
    required _AwkSymbolScope? localScope,
    required _AwkSymbolScope globalScope,
    required Map<String, Set<String>> arrayParameters,
  }) {
    switch (statement) {
      case _AwkBlockStatement(statements: final List<_AwkStatement> statements):
        for (final _AwkStatement child in statements) {
          _analyzeStatement(
            child,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
      case _AwkPrintStatement(
        arguments: final List<_AwkExpression> arguments,
        redirect: final _AwkOutputRedirect? redirect,
      ):
        for (final _AwkExpression argument in arguments) {
          _analyzeExpression(
            argument,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
        if (redirect != null) {
          _analyzeExpression(
            redirect.target,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
      case _AwkPrintfStatement(
        format: final _AwkExpression format,
        arguments: final List<_AwkExpression> arguments,
        redirect: final _AwkOutputRedirect? redirect,
      ):
        _analyzeExpression(
          format,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        for (final _AwkExpression argument in arguments) {
          _analyzeExpression(
            argument,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
        if (redirect != null) {
          _analyzeExpression(
            redirect.target,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
      case _AwkAssignmentStatement(
        target: final _AwkAssignmentTarget target,
        value: final _AwkExpression value,
      ):
        _analyzeAssignmentTarget(
          target,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _analyzeExpression(
          value,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkIfStatement(
        condition: final _AwkExpression condition,
        thenBranch: final _AwkStatement thenBranch,
        elseBranch: final _AwkStatement? elseBranch,
      ):
        _analyzeExpression(
          condition,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _analyzeStatement(
          thenBranch,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        if (elseBranch != null) {
          _analyzeStatement(
            elseBranch,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
      case _AwkWhileStatement(
        condition: final _AwkExpression condition,
        body: final _AwkStatement body,
      ):
        _analyzeExpression(
          condition,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _analyzeStatement(
          body,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkDoWhileStatement(
        body: final _AwkStatement body,
        condition: final _AwkExpression condition,
      ):
        _analyzeStatement(
          body,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _analyzeExpression(
          condition,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkForStatement(
        initializer: final _AwkExpression? initializer,
        condition: final _AwkExpression? condition,
        update: final _AwkExpression? update,
        body: final _AwkStatement body,
      ):
        if (initializer != null) {
          _analyzeExpression(
            initializer,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
        if (condition != null) {
          _analyzeExpression(
            condition,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
        if (update != null) {
          _analyzeExpression(
            update,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
        _analyzeStatement(
          body,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkForInStatement(
        variableName: final String variableName,
        arrayName: final String arrayName,
        body: final _AwkStatement body,
      ):
        _registerNameUse(
          variableName,
          _AwkNameKind.scalar,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
        _registerNameUse(
          arrayName,
          _AwkNameKind.array,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
        _analyzeStatement(
          body,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkDeleteStatement(
        name: final String name,
        indices: final List<_AwkExpression>? indices,
      ):
        _registerNameUse(
          name,
          _AwkNameKind.array,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
        if (indices != null) {
          for (final _AwkExpression index in indices) {
            _analyzeExpression(
              index,
              parameterNames: parameterNames,
              localScope: localScope,
              globalScope: globalScope,
              arrayParameters: arrayParameters,
            );
          }
        }
      case _AwkReturnStatement(value: final _AwkExpression? value)
          when value != null:
        _analyzeExpression(
          value,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkExitStatement(value: final _AwkExpression? value)
          when value != null:
        _analyzeExpression(
          value,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkExpressionStatement(expression: final _AwkExpression expression):
        _analyzeExpression(
          expression,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkNextStatement() ||
          _AwkNextFileStatement() ||
          _AwkBreakStatement() ||
          _AwkContinueStatement():
        return;
      case _AwkReturnStatement() || _AwkExitStatement():
        return;
    }
  }

  void _analyzeAssignmentTarget(
    _AwkAssignmentTarget target, {
    required Set<String> parameterNames,
    required _AwkSymbolScope? localScope,
    required _AwkSymbolScope globalScope,
    required Map<String, Set<String>> arrayParameters,
  }) {
    switch (target) {
      case _AwkVariableTarget(name: final String name):
        _registerNameUse(
          name,
          _AwkNameKind.scalar,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
      case _AwkFieldTarget(
        indexExpression: final _AwkExpression indexExpression,
      ):
        _analyzeExpression(
          indexExpression,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkArrayTarget(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ):
        _registerNameUse(
          name,
          _AwkNameKind.array,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
        for (final _AwkExpression index in indices) {
          _analyzeExpression(
            index,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
    }
  }

  void _analyzeExpression(
    _AwkExpression expression, {
    required Set<String> parameterNames,
    required _AwkSymbolScope? localScope,
    required _AwkSymbolScope globalScope,
    required Map<String, Set<String>> arrayParameters,
  }) {
    switch (expression) {
      case _AwkStringLiteral() || _AwkNumberLiteral() || _AwkRegexLiteral():
        return;
      case _AwkVariableReference(name: final String name):
        _registerNameUse(
          name,
          _AwkNameKind.scalar,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
      case _AwkFieldReference(
        indexExpression: final _AwkExpression indexExpression,
      ):
        _analyzeExpression(
          indexExpression,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkArrayReference(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ):
        _registerNameUse(
          name,
          _AwkNameKind.array,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
        for (final _AwkExpression index in indices) {
          _analyzeExpression(
            index,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
      case _AwkCallExpression(
        name: final String name,
        arguments: final List<_AwkExpression> arguments,
      ):
        _analyzeCallExpression(
          name,
          arguments,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkUnaryExpression(operand: final _AwkExpression operand):
        _analyzeExpression(
          operand,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkBinaryExpression(
        left: final _AwkExpression left,
        right: final _AwkExpression right,
      ):
        _analyzeExpression(
          left,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _analyzeExpression(
          right,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkConditionalExpression(
        condition: final _AwkExpression condition,
        whenTrue: final _AwkExpression whenTrue,
        whenFalse: final _AwkExpression whenFalse,
      ):
        _analyzeExpression(
          condition,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _analyzeExpression(
          whenTrue,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _analyzeExpression(
          whenFalse,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkTupleExpression(elements: final List<_AwkExpression> elements):
        for (final _AwkExpression element in elements) {
          _analyzeExpression(
            element,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
      case _AwkInExpression(
        element: final _AwkExpression element,
        arrayName: final String arrayName,
      ):
        _analyzeExpression(
          element,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _registerNameUse(
          arrayName,
          _AwkNameKind.array,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
      case _AwkAssignmentExpression(
        target: final _AwkAssignmentTarget target,
        value: final _AwkExpression value,
      ):
        _analyzeAssignmentTarget(
          target,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
        _analyzeExpression(
          value,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      case _AwkGetlineExpression(
        target: final _AwkAssignmentTarget? target,
        source: final _AwkExpression? source,
      ):
        if (target != null) {
          _analyzeAssignmentTarget(
            target,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
        if (source != null) {
          _analyzeExpression(
            source,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
      case _AwkConcatenation(parts: final List<_AwkExpression> parts):
        for (final _AwkExpression part in parts) {
          _analyzeExpression(
            part,
            parameterNames: parameterNames,
            localScope: localScope,
            globalScope: globalScope,
            arrayParameters: arrayParameters,
          );
        }
      case _AwkUpdateExpression(target: final _AwkAssignmentTarget target):
        _analyzeAssignmentTarget(
          target,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
    }
  }

  void _analyzeCallExpression(
    String name,
    List<_AwkExpression> arguments, {
    required Set<String> parameterNames,
    required _AwkSymbolScope? localScope,
    required _AwkSymbolScope globalScope,
    required Map<String, Set<String>> arrayParameters,
  }) {
    if (name == 'length' && arguments.length == 1) {
      final _AwkExpression argument = arguments.single;
      if (argument is! _AwkVariableReference) {
        _analyzeExpression(
          argument,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      }
      return;
    }

    if (name == 'split' && arguments.length >= 2) {
      _analyzeExpression(
        arguments[0],
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
        arrayParameters: arrayParameters,
      );
      _analyzeArrayActual(
        arguments[1],
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
      );
      for (final _AwkExpression argument in arguments.skip(2)) {
        _analyzeExpression(
          argument,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      }
      return;
    }

    if (name == 'match' && arguments.length >= 3) {
      _analyzeExpression(
        arguments[0],
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
        arrayParameters: arrayParameters,
      );
      _analyzeExpression(
        arguments[1],
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
        arrayParameters: arrayParameters,
      );
      _analyzeArrayActual(
        arguments[2],
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
      );
      for (final _AwkExpression argument in arguments.skip(3)) {
        _analyzeExpression(
          argument,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      }
      return;
    }

    final _AwkFunctionDefinition? function = functions[name];
    if (function == null) {
      for (final _AwkExpression argument in arguments) {
        _analyzeExpression(
          argument,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      }
      return;
    }

    final Set<String> arrayFormals = arrayParameters[name] ?? const <String>{};
    for (int index = 0; index < arguments.length; index += 1) {
      final _AwkExpression argument = arguments[index];
      if (index < function.parameters.length &&
          arrayFormals.contains(function.parameters[index])) {
        _analyzeArrayActual(
          argument,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
        );
      } else {
        _analyzeExpression(
          argument,
          parameterNames: parameterNames,
          localScope: localScope,
          globalScope: globalScope,
          arrayParameters: arrayParameters,
        );
      }
    }
  }

  void _analyzeArrayActual(
    _AwkExpression expression, {
    required Set<String> parameterNames,
    required _AwkSymbolScope? localScope,
    required _AwkSymbolScope globalScope,
  }) {
    if (expression case _AwkVariableReference(name: final String name)) {
      _registerNameUse(
        name,
        _AwkNameKind.array,
        parameterNames: parameterNames,
        localScope: localScope,
        globalScope: globalScope,
      );
    }
  }

  void _registerNameUse(
    String name,
    _AwkNameKind kind, {
    required Set<String> parameterNames,
    required _AwkSymbolScope? localScope,
    required _AwkSymbolScope globalScope,
  }) {
    final _AwkSymbolScope scope =
        localScope != null && parameterNames.contains(name)
        ? localScope
        : globalScope;
    scope.register(name, kind);
  }
}

final class _AwkRuntime {
  _AwkRuntime(
    this.program, {
    required this.stdinContent,
    this.stdinReadError,
    required this.initialAssignments,
    required this.argv,
    required this.commandName,
    this.workingDirectory,
    this.processEnvironment,
  });

  final DashAwkProgram program;
  final String stdinContent;
  final String? stdinReadError;
  final List<MapEntry<String, String>> initialAssignments;
  final List<String> argv;
  final String commandName;
  final String? workingDirectory;
  final Map<String, String>? processEnvironment;
  final BytesBuilder _stdoutBuilder = BytesBuilder(copy: false);
  final BytesBuilder _stderrBuilder = BytesBuilder(copy: false);
  final Map<String, _AwkValue> _variables = <String, _AwkValue>{};
  final Map<String, LinkedHashMap<String, _AwkValue>> _arrays =
      <String, LinkedHashMap<String, _AwkValue>>{};
  final List<_AwkCallFrame> _frames = <_AwkCallFrame>[];
  final Map<_AwkRule, bool> _activeRangeRules = <_AwkRule, bool>{};
  final Map<String, _AwkFileInputCursor> _redirectInputs =
      <String, _AwkFileInputCursor>{};
  final Map<String, _AwkPipeInputCursor> _pipeInputs =
      <String, _AwkPipeInputCursor>{};
  final Map<String, _AwkOutputFileState> _outputFiles =
      <String, _AwkOutputFileState>{};
  final Map<String, _AwkOutputPipeState> _outputPipes =
      <String, _AwkOutputPipeState>{};

  String _fieldSeparator = ' ';
  String _recordSeparator = '\n';
  String _outputFieldSeparator = ' ';
  String _outputRecordSeparator = '\n';
  String _conversionFormat = '%.6g';
  String _outputFormat = '%.6g';
  String _subsep = '\u001c';
  String _currentRecord = '';
  List<_AwkValue> _currentFields = const <_AwkValue>[];
  int _recordNumber = 0;
  int _fileRecordNumber = 0;
  String _currentFileName = '';
  bool _inMainRecord = false;
  int _matchStart = 0;
  int _matchLength = -1;
  int _nextArgvIndex = 1;
  int _stdinOffset = 0;
  bool _usedImplicitStdin = false;
  bool _sawExplicitInputOperand = false;
  _AwkMainInputState? _activeMainInput;
  int _exitCode = 0;
  bool _runningEndRules = false;
  math.Random _random = math.Random(1);
  int _randomSeed = 1;

  DashAwkExecutionResult execute() {
    _initializeBuiltInArrays();
    for (final MapEntry<String, String> assignment in initialAssignments) {
      _assignVariable(
        assignment.key,
        _AwkValue.fromExternalString(assignment.value),
      );
    }

    bool runEnd = true;
    try {
      _runRules(program.beginRules);
      while (true) {
        final _AwkRecordRead? record = _readNextMainInputRecord();
        if (record == null) {
          break;
        }
        _setRecord(record.text);
        _inMainRecord = true;
        try {
          _runRules(program.mainRules);
        } on _AwkNextSignal {
          // `next` skips the rest of the current record.
        } on _AwkNextFileSignal {
          _skipCurrentInputFile();
        } finally {
          _inMainRecord = false;
        }
      }
    } on _AwkExitSignal catch (signal) {
      _exitCode = signal.exitCode;
      runEnd = !signal.fromEndRule;
    }

    if (runEnd) {
      _runningEndRules = true;
      try {
        _runRules(program.endRules);
      } on _AwkExitSignal catch (signal) {
        _exitCode = signal.exitCode;
      } finally {
        _runningEndRules = false;
      }
    }

    _flushAllOutputPipes();
    _cleanupOutputPipes();

    return DashAwkExecutionResult(
      stdoutBytes: _stdoutBuilder.takeBytes(),
      stderrBytes: _stderrBuilder.takeBytes(),
      exitCode: _exitCode,
    );
  }

  _AwkRecord? _nextRecord(String content, int offset) {
    if (offset >= content.length) {
      return null;
    }

    if (_recordSeparator.isEmpty) {
      return _nextBlankLineRecord(content, offset);
    }
    if (_recordSeparator.length == 1) {
      final String separator = _recordSeparator;
      final int separatorIndex = content.indexOf(separator, offset);
      if (separatorIndex == -1) {
        return _AwkRecord(content.substring(offset), content.length);
      }
      return _AwkRecord(
        content.substring(offset, separatorIndex),
        separatorIndex + separator.length,
      );
    }

    return _nextRegexSeparatedRecord(content, offset);
  }

  _AwkRecord? _nextRegexSeparatedRecord(String content, int offset) {
    final RegExp separatorPattern;
    try {
      separatorPattern = RegExp(
        _translateAwkEreToDartPattern(_recordSeparator),
      );
    } on FormatException catch (error) {
      throw DashAwkRuntimeException(
        'invalid record separator: ${error.message}',
      );
    }

    int recordStart = offset;
    while (recordStart < content.length) {
      if (_trimTrailingRecordNewlines(content.substring(recordStart)).isEmpty) {
        return null;
      }
      Match? nextMatch;
      for (final Match match in separatorPattern.allMatches(
        content,
        recordStart,
      )) {
        if (match.end > match.start) {
          nextMatch = match;
          break;
        }
      }
      if (nextMatch == null) {
        return _AwkRecord(content.substring(recordStart), content.length);
      }
      if (nextMatch.start == recordStart) {
        recordStart = nextMatch.end;
        continue;
      }
      return _AwkRecord(
        content.substring(recordStart, nextMatch.start),
        nextMatch.end,
      );
    }
    return null;
  }

  _AwkRecord? _nextBlankLineRecord(String content, int offset) {
    int index = offset;
    while (index < content.length &&
        (content[index] == '\n' || content[index] == '\r')) {
      index += 1;
    }
    if (index >= content.length) {
      return null;
    }

    int separatorStart = -1;
    for (int current = index; current < content.length - 1; current += 1) {
      if (content[current] == '\n' && content[current + 1] == '\n') {
        separatorStart = current;
        break;
      }
    }

    if (separatorStart == -1) {
      return _AwkRecord(
        _trimTrailingRecordNewlines(content.substring(index)),
        content.length,
      );
    }

    int nextOffset = separatorStart + 2;
    while (nextOffset < content.length &&
        (content[nextOffset] == '\n' || content[nextOffset] == '\r')) {
      nextOffset += 1;
    }
    return _AwkRecord(content.substring(index, separatorStart), nextOffset);
  }

  String _trimTrailingRecordNewlines(String value) {
    int end = value.length;
    while (end > 0 && (value[end - 1] == '\n' || value[end - 1] == '\r')) {
      end -= 1;
    }
    return value.substring(0, end);
  }

  _AwkRecordRead? _readNextMainInputRecord() {
    while (true) {
      final _AwkMainInputState? activeInput = _activeMainInput;
      if (activeInput == null) {
        if (_activateNextMainInputOperand()) {
          continue;
        }
        if (!_usedImplicitStdin && !_sawExplicitInputOperand) {
          _usedImplicitStdin = true;
          _openMainInputFromStdin('-');
          continue;
        }
        return null;
      }

      final _AwkRecord? record = _nextRecord(
        activeInput.content,
        activeInput.offset,
      );
      if (record == null) {
        _clearActiveMainInput();
        continue;
      }

      activeInput.offset = record.nextOffset;
      if (activeInput.fromStdin) {
        _stdinOffset = record.nextOffset;
      }
      _currentFileName = activeInput.name;
      _recordNumber += 1;
      _fileRecordNumber += 1;
      return _AwkRecordRead(record.text, activeInput.name, true);
    }
  }

  bool _activateNextMainInputOperand() {
    while (_nextArgvIndex < _currentArgc) {
      final String operand = _readArgvOperand(_nextArgvIndex);
      _nextArgvIndex += 1;
      if (operand.isEmpty) {
        continue;
      }
      if (_isAwkAssignmentOperand(operand)) {
        _applyCommandLineAssignmentOperand(operand);
        continue;
      }
      _sawExplicitInputOperand = true;
      _openMainInputOperand(operand);
      return true;
    }
    return false;
  }

  int get _currentArgc {
    final int value = _readVariable('ARGC').numberValue.truncate();
    return value < 1 ? 1 : value;
  }

  String _readArgvOperand(int index) {
    final LinkedHashMap<String, _AwkValue> argvValues =
        _arrays['ARGV'] ?? LinkedHashMap<String, _AwkValue>();
    return _valueToString(
      argvValues['$index'] ?? const _AwkValue.uninitialized(),
    );
  }

  bool _isAwkAssignmentOperand(String operand) {
    final int separatorIndex = operand.indexOf('=');
    if (separatorIndex <= 0) {
      return false;
    }
    final String name = operand.substring(0, separatorIndex);
    if (!_isIdentifierStart(name[0])) {
      return false;
    }
    for (int index = 1; index < name.length; index += 1) {
      if (!_isIdentifierPart(name[index])) {
        return false;
      }
    }
    return true;
  }

  void _applyCommandLineAssignmentOperand(String operand) {
    final int separatorIndex = operand.indexOf('=');
    _assignVariable(
      operand.substring(0, separatorIndex),
      _AwkValue.fromExternalString(operand.substring(separatorIndex + 1)),
    );
  }

  void _openMainInputOperand(String operand) {
    if (operand == '-') {
      _openMainInputFromStdin(operand);
      return;
    }
    final String path = _resolveAwkPath(operand);
    try {
      _activeMainInput = _AwkMainInputState(
        name: operand,
        content: File(
          path,
        ).readAsStringSync(encoding: const Utf8Codec(allowMalformed: true)),
      );
      _currentFileName = operand;
      _fileRecordNumber = 0;
    } on FileSystemException catch (error) {
      throw DashAwkRuntimeException('cannot open $operand: ${error.message}');
    }
  }

  void _openMainInputFromStdin(String displayName) {
    if (stdinReadError != null) {
      final String message = stdinReadError!.trimRight();
      throw DashAwkRuntimeException(
        message.isEmpty ? 'cannot read standard input' : message,
      );
    }
    _activeMainInput = _AwkMainInputState(
      name: displayName,
      content: stdinContent,
      offset: _stdinOffset,
      fromStdin: true,
    );
    _currentFileName = displayName;
    _fileRecordNumber = 0;
  }

  void _clearActiveMainInput() {
    _activeMainInput = null;
    _fileRecordNumber = 0;
  }

  void _runRules(List<_AwkRule> rules) {
    for (final _AwkRule rule in rules) {
      if (!_ruleApplies(rule)) {
        continue;
      }
      _runAction(rule.action);
    }
  }

  bool _ruleApplies(_AwkRule rule) {
    final _AwkRulePattern? pattern = rule.pattern;
    if (pattern == null) {
      return true;
    }
    if (pattern case _AwkExpressionRulePattern(
      expression: final _AwkExpression expression,
    )) {
      return _evaluatePatternExpression(expression);
    }
    final bool active = _activeRangeRules[rule] ?? false;
    if (pattern case _AwkRangeRulePattern(
      start: final _AwkExpression start,
      end: final _AwkExpression end,
    )) {
      if (active) {
        if (_evaluatePatternExpression(end)) {
          _activeRangeRules[rule] = false;
        }
        return true;
      }
      if (_evaluatePatternExpression(start)) {
        _activeRangeRules[rule] = !_evaluatePatternExpression(end);
        return true;
      }
    }
    return false;
  }

  void _runAction(_AwkAction? action) {
    if (action == null) {
      _writeOutput(<String>[_currentRecord]);
      return;
    }
    for (final _AwkStatement statement in action.statements) {
      _executeStatement(statement);
    }
  }

  void _executeStatement(_AwkStatement statement) {
    switch (statement) {
      case _AwkBlockStatement(statements: final List<_AwkStatement> statements):
        for (final _AwkStatement nested in statements) {
          _executeStatement(nested);
        }
      case _AwkPrintStatement(arguments: final List<_AwkExpression> arguments):
        if (arguments.isEmpty) {
          _writeOutput(<String>[_currentRecord], redirect: statement.redirect);
          return;
        }
        _writeOutput(
          arguments
              .map((final _AwkExpression expression) {
                return _valueToString(
                  _evaluateExpression(expression),
                  forOutput: true,
                );
              })
              .toList(growable: false),
          redirect: statement.redirect,
        );
      case _AwkPrintfStatement(
        format: final _AwkExpression format,
        arguments: final List<_AwkExpression> arguments,
        redirect: final _AwkOutputRedirect? redirect,
      ):
        _writeFormatted(
          _valueToString(_evaluateExpression(format)),
          arguments.map(_evaluateExpression).toList(growable: false),
          redirect: redirect,
        );
      case _AwkAssignmentStatement(
        target: final _AwkAssignmentTarget target,
        operator: final String operator,
        value: final _AwkExpression value,
      ):
        _applyAssignment(target, operator, _evaluateExpression(value));
      case _AwkIfStatement(
        condition: final _AwkExpression condition,
        thenBranch: final _AwkStatement thenBranch,
        elseBranch: final _AwkStatement? elseBranch,
      ):
        if (_evaluateExpression(condition).isTruthy) {
          _executeStatement(thenBranch);
        } else if (elseBranch != null) {
          _executeStatement(elseBranch);
        }
      case _AwkWhileStatement(
        condition: final _AwkExpression condition,
        body: final _AwkStatement body,
      ):
        while (_evaluateExpression(condition).isTruthy) {
          try {
            _executeStatement(body);
          } on _AwkContinueSignal {
            continue;
          } on _AwkBreakSignal {
            break;
          }
        }
      case _AwkDoWhileStatement(
        body: final _AwkStatement body,
        condition: final _AwkExpression condition,
      ):
        while (true) {
          try {
            _executeStatement(body);
          } on _AwkContinueSignal {
            // Continue still evaluates the loop condition.
          } on _AwkBreakSignal {
            break;
          }
          if (!_evaluateExpression(condition).isTruthy) {
            break;
          }
        }
      case _AwkForStatement(
        initializer: final _AwkExpression? initializer,
        condition: final _AwkExpression? condition,
        update: final _AwkExpression? update,
        body: final _AwkStatement body,
      ):
        if (initializer != null) {
          _evaluateExpression(initializer);
        }
        while (condition == null || _evaluateExpression(condition).isTruthy) {
          bool didContinue = false;
          try {
            _executeStatement(body);
          } on _AwkContinueSignal {
            didContinue = true;
          } on _AwkBreakSignal {
            break;
          }
          if (update != null) {
            _evaluateExpression(update);
          }
          if (didContinue) {
            continue;
          }
        }
      case _AwkForInStatement(
        variableName: final String variableName,
        arrayName: final String arrayName,
        body: final _AwkStatement body,
      ):
        final List<String> keys = _readArray(
          arrayName,
        ).keys.toList(growable: false);
        for (final String key in keys) {
          _assignVariable(variableName, _AwkValue.string(key));
          try {
            _executeStatement(body);
          } on _AwkContinueSignal {
            continue;
          } on _AwkBreakSignal {
            break;
          }
        }
      case _AwkNextStatement():
        if (!_inMainRecord) {
          throw const DashAwkRuntimeException(
            'next is only valid for input records',
          );
        }
        throw const _AwkNextSignal();
      case _AwkNextFileStatement():
        if (!_inMainRecord || _runningEndRules || _frames.isNotEmpty) {
          throw const DashAwkRuntimeException(
            'nextfile is only valid in top-level input processing',
          );
        }
        throw const _AwkNextFileSignal();
      case _AwkBreakStatement():
        throw const _AwkBreakSignal();
      case _AwkContinueStatement():
        throw const _AwkContinueSignal();
      case _AwkReturnStatement(value: final _AwkExpression? value):
        throw _AwkReturnSignal(
          value == null
              ? const _AwkValue.string('')
              : _evaluateExpression(value),
        );
      case _AwkDeleteStatement(
        name: final String name,
        indices: final List<_AwkExpression>? indices,
      ):
        if (indices == null) {
          _deleteArray(name);
        } else {
          _deleteArrayElement(name, _evaluateArrayKey(indices));
        }
      case _AwkExitStatement(value: final _AwkExpression? value):
        throw _AwkExitSignal(
          value == null
              ? _exitCode
              : _evaluateExpression(value).numberValue.truncate(),
          fromEndRule: _runningEndRules,
        );
      case _AwkExpressionStatement(expression: final _AwkExpression expression):
        _evaluateExpression(expression);
    }
  }

  void _assignTarget(_AwkAssignmentTarget target, _AwkValue value) {
    switch (target) {
      case _AwkVariableTarget(name: final String name):
        _assignVariable(name, value);
      case _AwkFieldTarget(indexExpression: final _AwkExpression indexExpr):
        _assignField(_evaluateFieldIndex(indexExpr), value);
      case _AwkArrayTarget(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ):
        _assignArrayElement(name, _evaluateArrayKey(indices), value);
    }
  }

  _AwkValue _evaluateExpression(_AwkExpression expression) {
    return switch (expression) {
      _AwkStringLiteral(value: final String value) => _AwkValue.string(value),
      _AwkNumberLiteral(source: final String source) => _AwkValue.number(
        _parseNumber(source),
      ),
      _AwkRegexLiteral(
        source: final String source,
        pattern: final RegExp regex,
      ) =>
        _AwkValue.regex(source, regex, regex.hasMatch(_currentRecord)),
      _AwkVariableReference(name: final String name) => _readScalarVariable(
        name,
      ),
      _AwkFieldReference(indexExpression: final _AwkExpression indexExpr) =>
        _readField(_evaluateFieldIndex(indexExpr)),
      _AwkArrayReference(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ) =>
        _readArrayElement(name, _evaluateArrayKey(indices)),
      _AwkCallExpression(
        name: final String name,
        arguments: final List<_AwkExpression> args,
      ) =>
        _evaluateCall(name, args),
      _AwkUnaryExpression(
        operator: final String operator,
        operand: final _AwkExpression operand,
      ) =>
        _evaluateUnary(operator, operand),
      _AwkBinaryExpression(
        operator: final String operator,
        left: final _AwkExpression left,
        right: final _AwkExpression right,
      ) =>
        _evaluateBinary(operator, left, right),
      _AwkConditionalExpression(
        condition: final _AwkExpression condition,
        whenTrue: final _AwkExpression whenTrue,
        whenFalse: final _AwkExpression whenFalse,
      ) =>
        _evaluateExpression(condition).isTruthy
            ? _evaluateExpression(whenTrue)
            : _evaluateExpression(whenFalse),
      _AwkTupleExpression(elements: final List<_AwkExpression> elements) =>
        _AwkValue.string(_evaluateArrayKey(elements)),
      _AwkInExpression(
        element: final _AwkExpression element,
        arrayName: final String arrayName,
      ) =>
        _AwkValue.boolean(
          _readArray(
            arrayName,
          ).containsKey(_valueToString(_evaluateExpression(element))),
        ),
      _AwkAssignmentExpression(
        target: final _AwkAssignmentTarget target,
        operator: final String operator,
        value: final _AwkExpression value,
      ) =>
        _evaluateAssignmentExpression(target, operator, value),
      _AwkGetlineExpression(
        target: final _AwkAssignmentTarget? target,
        source: final _AwkExpression? source,
        sourceMode: final _AwkGetlineSourceMode sourceMode,
      ) =>
        _evaluateGetline(
          target: target,
          source: source,
          sourceMode: sourceMode,
        ),
      _AwkConcatenation(parts: final List<_AwkExpression> parts) =>
        _AwkValue.string(
          parts.map((final _AwkExpression part) {
            return _valueToString(_evaluateExpression(part));
          }).join(),
        ),
      _AwkUpdateExpression(
        target: final _AwkAssignmentTarget target,
        operator: final String operator,
        isPrefix: final bool isPrefix,
      ) =>
        _evaluateUpdate(target, operator, isPrefix: isPrefix),
    };
  }

  _AwkValue _evaluateAssignmentExpression(
    _AwkAssignmentTarget target,
    String operator,
    _AwkExpression value,
  ) {
    final _AwkValue evaluated = _evaluateExpression(value);
    return _applyAssignment(target, operator, evaluated);
  }

  _AwkValue _applyAssignment(
    _AwkAssignmentTarget target,
    String operator,
    _AwkValue evaluated,
  ) {
    if (operator == '=') {
      _assignTarget(target, evaluated);
      return evaluated;
    }

    final _AwkValue current = _readTargetValue(target);
    final _AwkValue combined = switch (operator) {
      '+=' => _AwkValue.number(current.numberValue + evaluated.numberValue),
      '-=' => _AwkValue.number(current.numberValue - evaluated.numberValue),
      '*=' => _AwkValue.number(current.numberValue * evaluated.numberValue),
      '/=' => _AwkValue.number(current.numberValue / evaluated.numberValue),
      '%=' => _AwkValue.number(current.numberValue % evaluated.numberValue),
      '^=' => _AwkValue.number(
        math.pow(current.numberValue, evaluated.numberValue).toDouble(),
      ),
      _ => throw DashAwkRuntimeException(
        'unsupported assignment operator `$operator`',
      ),
    };
    _assignTarget(target, combined);
    return combined;
  }

  _AwkValue _readTargetValue(_AwkAssignmentTarget target) {
    return switch (target) {
      _AwkVariableTarget(name: final String name) => _readScalarVariable(name),
      _AwkFieldTarget(indexExpression: final _AwkExpression indexExpression) =>
        _readField(_evaluateFieldIndex(indexExpression)),
      _AwkArrayTarget(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ) =>
        _readArrayElement(name, _evaluateArrayKey(indices)),
    };
  }

  _AwkValue _evaluateUnary(String operator, _AwkExpression operand) {
    final _AwkValue value = _evaluateExpression(operand);
    return switch (operator) {
      '!' => _AwkValue.boolean(!value.isTruthy),
      '+' => _AwkValue.number(value.numberValue),
      '-' => _AwkValue.number(-value.numberValue),
      _ => throw DashAwkRuntimeException(
        'unsupported unary operator `$operator`',
      ),
    };
  }

  _AwkValue _evaluateBinary(
    String operator,
    _AwkExpression leftExpression,
    _AwkExpression rightExpression,
  ) {
    if (operator == '&&') {
      final _AwkValue left = _evaluateExpression(leftExpression);
      if (!left.isTruthy) {
        return _AwkValue.boolean(false);
      }
      return _AwkValue.boolean(_evaluateExpression(rightExpression).isTruthy);
    }
    if (operator == '||') {
      final _AwkValue left = _evaluateExpression(leftExpression);
      if (left.isTruthy) {
        return _AwkValue.boolean(true);
      }
      return _AwkValue.boolean(_evaluateExpression(rightExpression).isTruthy);
    }

    final _AwkValue left = _evaluateExpression(leftExpression);
    final _AwkValue right = _evaluateExpression(rightExpression);

    switch (operator) {
      case '+':
        return _AwkValue.number(left.numberValue + right.numberValue);
      case '-':
        return _AwkValue.number(left.numberValue - right.numberValue);
      case '^':
        return _AwkValue.number(
          math.pow(left.numberValue, right.numberValue).toDouble(),
        );
      case '*':
        return _AwkValue.number(left.numberValue * right.numberValue);
      case '/':
        if (right.numberValue == 0) {
          throw const DashAwkRuntimeException('division by zero');
        }
        return _AwkValue.number(left.numberValue / right.numberValue);
      case '%':
        if (right.numberValue == 0) {
          throw const DashAwkRuntimeException('division by zero');
        }
        return _AwkValue.number(left.numberValue % right.numberValue);
      case '==':
        return _AwkValue.boolean(_compareValues(left, right) == 0);
      case '!=':
        return _AwkValue.boolean(_compareValues(left, right) != 0);
      case '<':
        return _AwkValue.boolean(_compareValues(left, right) < 0);
      case '<=':
        return _AwkValue.boolean(_compareValues(left, right) <= 0);
      case '>':
        return _AwkValue.boolean(_compareValues(left, right) > 0);
      case '>=':
        return _AwkValue.boolean(_compareValues(left, right) >= 0);
      case '~':
        return _AwkValue.boolean(
          _regexForValue(right).hasMatch(_valueToString(left)),
        );
      case '!~':
        return _AwkValue.boolean(
          !_regexForValue(right).hasMatch(_valueToString(left)),
        );
      default:
        throw DashAwkRuntimeException(
          'unsupported binary operator `$operator`',
        );
    }
  }

  _AwkValue _evaluateUpdate(
    _AwkAssignmentTarget target,
    String operator, {
    required bool isPrefix,
  }) {
    final _AwkValue before = _readTargetValue(target);
    final double afterNumber = switch (operator) {
      '++' => before.numberValue + 1,
      '--' => before.numberValue - 1,
      _ => throw DashAwkRuntimeException(
        'unsupported update operator `$operator`',
      ),
    };
    final _AwkValue after = _AwkValue.number(afterNumber);
    _assignTarget(target, after);
    return isPrefix ? after : _AwkValue.number(before.numberValue);
  }

  int _compareValues(_AwkValue left, _AwkValue right) {
    if (left.prefersNumericComparison && right.prefersNumericComparison) {
      final double delta = left.numberValue - right.numberValue;
      if (delta < 0) {
        return -1;
      }
      if (delta > 0) {
        return 1;
      }
      return 0;
    }
    return _valueToString(left).compareTo(_valueToString(right));
  }

  RegExp _regexForValue(_AwkValue value) {
    if (value.regexValue != null) {
      return value.regexValue!;
    }
    try {
      return RegExp(_translateAwkEreToDartPattern(_valueToString(value)));
    } on FormatException catch (error) {
      throw DashAwkRuntimeException(
        'invalid regular expression: ${error.message}',
      );
    }
  }

  _AwkValue _evaluateCall(String name, List<_AwkExpression> arguments) {
    switch (name) {
      case 'length':
        if (arguments.length > 1) {
          throw const DashAwkRuntimeException(
            'length accepts at most one argument',
          );
        }
        if (arguments.isEmpty) {
          return _AwkValue.number(_currentRecord.length);
        }
        final _AwkExpression argument = arguments.single;
        if (argument case _AwkVariableReference(name: final String arrayName)) {
          final LinkedHashMap<String, _AwkValue>? array = _lookupArray(
            arrayName,
          );
          if (array != null) {
            return _AwkValue.number(array.length);
          }
        }
        return _AwkValue.number(
          _valueToString(_evaluateExpression(argument)).length,
        );
      case 'substr':
        if (arguments.length < 2 || arguments.length > 3) {
          throw const DashAwkRuntimeException(
            'substr requires two or three arguments',
          );
        }
        final String text = _valueToString(_evaluateExpression(arguments[0]));
        final int start = _evaluateExpression(
          arguments[1],
        ).numberValue.truncate();
        final int length = arguments.length == 3
            ? _evaluateExpression(arguments[2]).numberValue.truncate()
            : text.length;
        return _AwkValue.string(_substr(text, start, length));
      case 'split':
        if (arguments.length < 2 || arguments.length > 3) {
          throw const DashAwkRuntimeException(
            'split requires two or three arguments',
          );
        }
        final _AwkExpression target = arguments[1];
        if (target case _AwkVariableReference(name: final String arrayName)) {
          final String text = _valueToString(_evaluateExpression(arguments[0]));
          final String separator = arguments.length == 3
              ? _valueToString(_evaluateExpression(arguments[2]))
              : _fieldSeparator;
          final List<String> pieces = _splitText(text, separator);
          final LinkedHashMap<String, _AwkValue> array = _ensureArray(
            arrayName,
          );
          array.clear();
          for (int index = 0; index < pieces.length; index += 1) {
            array['${index + 1}'] = _AwkValue.fromExternalString(pieces[index]);
          }
          return _AwkValue.number(pieces.length);
        }
        throw const DashAwkRuntimeException(
          'split target must be an array variable',
        );
      case 'index':
        if (arguments.length != 2) {
          throw const DashAwkRuntimeException('index requires two arguments');
        }
        final String haystack = _valueToString(
          _evaluateExpression(arguments[0]),
        );
        final String needle = _valueToString(_evaluateExpression(arguments[1]));
        final int index = haystack.indexOf(needle);
        return _AwkValue.number(index == -1 ? 0 : index + 1);
      case 'match':
        if (arguments.length < 2 || arguments.length > 3) {
          throw const DashAwkRuntimeException(
            'match requires two or three arguments',
          );
        }
        final String text = _valueToString(_evaluateExpression(arguments[0]));
        final RegExp pattern = _regexForValue(
          _evaluateExpression(arguments[1]),
        );
        LinkedHashMap<String, _AwkValue>? matchArray;
        if (arguments.length == 3) {
          final _AwkExpression target = arguments[2];
          if (target case _AwkVariableReference(name: final String arrayName)) {
            matchArray = _ensureArray(arrayName)..clear();
          } else {
            throw const DashAwkRuntimeException(
              'match array target must be an array variable',
            );
          }
        }
        final Match? match = pattern.firstMatch(text);
        if (match == null) {
          _matchStart = 0;
          _matchLength = -1;
          return _AwkValue.number(0);
        }
        _matchStart = match.start + 1;
        _matchLength = match.end - match.start;
        if (matchArray != null) {
          matchArray
            ..['0'] = _AwkValue.string(match.group(0) ?? '')
            ..['0${_subsep}start'] = _AwkValue.numericString(
              '$_matchStart',
              _matchStart.toDouble(),
            )
            ..['0${_subsep}length'] = _AwkValue.numericString(
              '$_matchLength',
              _matchLength.toDouble(),
            );
          for (int index = 1; index <= match.groupCount; index += 1) {
            final String? group = match.group(index);
            if (group == null) {
              continue;
            }
            matchArray['$index'] = _AwkValue.string(group);
          }
        }
        return _AwkValue.number(_matchStart);
      case 'tolower':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('tolower requires one argument');
        }
        return _AwkValue.string(
          _valueToString(_evaluateExpression(arguments.single)).toLowerCase(),
        );
      case 'toupper':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('toupper requires one argument');
        }
        return _AwkValue.string(
          _valueToString(_evaluateExpression(arguments.single)).toUpperCase(),
        );
      case 'int':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('int requires one argument');
        }
        return _AwkValue.number(
          _evaluateExpression(arguments.single).numberValue.truncate(),
        );
      case 'atan2':
        if (arguments.length != 2) {
          throw const DashAwkRuntimeException('atan2 requires two arguments');
        }
        return _AwkValue.number(
          math.atan2(
            _evaluateExpression(arguments[0]).numberValue,
            _evaluateExpression(arguments[1]).numberValue,
          ),
        );
      case 'cos':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('cos requires one argument');
        }
        return _AwkValue.number(
          math.cos(_evaluateExpression(arguments.single).numberValue),
        );
      case 'sin':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('sin requires one argument');
        }
        return _AwkValue.number(
          math.sin(_evaluateExpression(arguments.single).numberValue),
        );
      case 'exp':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('exp requires one argument');
        }
        return _AwkValue.number(
          math.exp(_evaluateExpression(arguments.single).numberValue),
        );
      case 'log':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('log requires one argument');
        }
        return _AwkValue.number(
          math.log(_evaluateExpression(arguments.single).numberValue),
        );
      case 'sqrt':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('sqrt requires one argument');
        }
        return _AwkValue.number(
          math.sqrt(_evaluateExpression(arguments.single).numberValue),
        );
      case 'rand':
        if (arguments.isNotEmpty) {
          throw const DashAwkRuntimeException('rand does not take arguments');
        }
        return _AwkValue.number(_random.nextDouble());
      case 'srand':
        if (arguments.length > 1) {
          throw const DashAwkRuntimeException(
            'srand accepts at most one argument',
          );
        }
        final int previousSeed = _randomSeed;
        final int nextSeed = arguments.isEmpty
            ? DateTime.now().microsecondsSinceEpoch & 0x7fffffff
            : _evaluateExpression(arguments.single).numberValue.truncate();
        _randomSeed = nextSeed;
        _random = math.Random(_randomSeed);
        return _AwkValue.number(previousSeed);
      case 'sprintf':
        if (arguments.isEmpty) {
          throw const DashAwkRuntimeException(
            'sprintf requires a format argument',
          );
        }
        return _AwkValue.string(
          _formatString(
            _valueToString(_evaluateExpression(arguments.first)),
            arguments.skip(1).map(_evaluateExpression).toList(growable: false),
          ),
        );
      case 'close':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('close requires one argument');
        }
        return _AwkValue.number(
          _closeAwkHandle(
            _valueToString(_evaluateExpression(arguments.single)),
          ),
        );
      case 'fflush':
        if (arguments.length > 1) {
          throw const DashAwkRuntimeException(
            'fflush accepts at most one argument',
          );
        }
        if (arguments.isEmpty) {
          return _AwkValue.number(_flushAllAwkOutputs());
        }
        return _AwkValue.number(
          _flushAwkHandle(
            _valueToString(_evaluateExpression(arguments.single)),
          ),
        );
      case 'system':
        if (arguments.length != 1) {
          throw const DashAwkRuntimeException('system requires one argument');
        }
        return _AwkValue.number(
          _runSystemCommand(
            _valueToString(_evaluateExpression(arguments.single)),
          ),
        );
      case 'sub':
        return _runSubstitution(arguments, replaceAll: false);
      case 'gsub':
        return _runSubstitution(arguments, replaceAll: true);
      default:
        final _AwkFunctionDefinition? function = program.functions[name];
        if (function != null) {
          return _evaluateUserFunction(function, arguments);
        }
        throw DashAwkRuntimeException('unsupported awk function `$name`');
    }
  }

  _AwkValue _evaluateUserFunction(
    _AwkFunctionDefinition function,
    List<_AwkExpression> arguments,
  ) {
    final _AwkCallFrame frame = _AwkCallFrame(
      function.parameters.toSet(),
      <String, _AwkValue>{},
      <String, LinkedHashMap<String, _AwkValue>>{},
    );
    for (int index = 0; index < function.parameters.length; index += 1) {
      final String parameter = function.parameters[index];
      if (function.arrayParameters.contains(parameter)) {
        if (index < arguments.length) {
          final _AwkExpression argument = arguments[index];
          if (argument case _AwkVariableReference(name: final String name)) {
            frame.arrays[parameter] = _bindArrayArgument(name);
          }
        }
        continue;
      }
      if (index >= arguments.length) {
        continue;
      }
      final _AwkExpression argument = arguments[index];
      frame.scalars[parameter] = _evaluateExpression(argument);
    }

    _frames.add(frame);
    try {
      _executeStatement(function.body);
    } on _AwkReturnSignal catch (signal) {
      return signal.value;
    } finally {
      _frames.removeLast();
    }
    return const _AwkValue.string('');
  }

  LinkedHashMap<String, _AwkValue> _bindArrayArgument(String name) {
    if (_isAwkSpecialVariableName(name)) {
      throw DashAwkRuntimeException(
        'attempt to use special variable `$name` in array context',
      );
    }
    if (program.functions.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use function `$name` in array context',
      );
    }

    final _AwkCallFrame? frame = _lookupFrame(name);
    if (frame != null) {
      frame.scalars.remove(name);
      return frame.arrays.putIfAbsent(
        name,
        LinkedHashMap<String, _AwkValue>.new,
      );
    }

    _variables.remove(name);
    return _arrays.putIfAbsent(name, LinkedHashMap<String, _AwkValue>.new);
  }

  _AwkValue _runSubstitution(
    List<_AwkExpression> arguments, {
    required bool replaceAll,
  }) {
    if (arguments.length < 2 || arguments.length > 3) {
      throw DashAwkRuntimeException(
        '${replaceAll ? 'gsub' : 'sub'} requires two or three arguments',
      );
    }
    final RegExp pattern = _regexForValue(_evaluateExpression(arguments[0]));
    final String replacement = _valueToString(
      _evaluateExpression(arguments[1]),
    );
    final _AwkLValue target = arguments.length == 3
        ? _resolveLValue(arguments[2])
        : _AwkFieldLValue(this, 0);
    final String original = _valueToString(target.read());
    final _AwkReplacementResult result = _replaceMatches(
      original,
      pattern,
      replacement,
      replaceAll: replaceAll,
    );
    target.write(_AwkValue.string(result.value));
    return _AwkValue.number(result.count);
  }

  _AwkReplacementResult _replaceMatches(
    String source,
    RegExp pattern,
    String replacement, {
    required bool replaceAll,
  }) {
    if (replaceAll) {
      int count = 0;
      final String replaced = source.replaceAllMapped(pattern, (Match match) {
        count += 1;
        return _expandAwkReplacement(replacement, match);
      });
      return _AwkReplacementResult(replaced, count);
    }

    final Match? match = pattern.firstMatch(source);
    if (match == null) {
      return _AwkReplacementResult(source, 0);
    }
    return _AwkReplacementResult(
      source.replaceRange(
        match.start,
        match.end,
        _expandAwkReplacement(replacement, match),
      ),
      1,
    );
  }

  String _expandAwkReplacement(String replacement, Match match) {
    final StringBuffer buffer = StringBuffer();
    int index = 0;
    while (index < replacement.length) {
      if (replacement[index] != r'\') {
        if (replacement[index] == '&') {
          buffer.write(match.group(0));
        } else {
          buffer.write(replacement[index]);
        }
        index += 1;
        continue;
      }

      int slashCount = 0;
      while (index < replacement.length && replacement[index] == r'\') {
        slashCount += 1;
        index += 1;
      }

      if (index >= replacement.length) {
        buffer.write(_repeatBackslashes(slashCount));
        continue;
      }

      final String next = replacement[index];
      if (next == '&') {
        buffer.write(_repeatBackslashes(slashCount ~/ 2));
        if (slashCount.isOdd) {
          buffer.write('&');
        } else {
          buffer.write(match.group(0));
        }
        index += 1;
        continue;
      }

      buffer.write(_repeatBackslashes(slashCount));
      buffer.write(next);
      index += 1;
    }
    return buffer.toString();
  }

  String _repeatBackslashes(int count) =>
      List<String>.filled(count, r'\').join();

  _AwkLValue _resolveLValue(_AwkExpression expression) {
    return switch (expression) {
      _AwkVariableReference(name: final String name) => _AwkVariableLValue(
        this,
        name,
      ),
      _AwkFieldReference(indexExpression: final _AwkExpression indexExpr) =>
        _AwkFieldLValue(this, _evaluateFieldIndex(indexExpr)),
      _AwkArrayReference(
        name: final String name,
        indices: final List<_AwkExpression> indices,
      ) =>
        _AwkArrayLValue(this, name, _evaluateArrayKey(indices)),
      _ => throw const DashAwkRuntimeException(
        'substitution target must be a variable, field, or array element',
      ),
    };
  }

  int _evaluateFieldIndex(_AwkExpression expression) {
    final String source = _valueToString(
      _evaluateExpression(expression),
    ).trim();
    final int? integerValue = int.tryParse(source);
    if (integerValue != null) {
      return integerValue;
    }
    final double? doubleValue = double.tryParse(source);
    if (doubleValue == null) {
      return 0;
    }
    return doubleValue.truncate();
  }

  String _evaluateArrayKey(List<_AwkExpression> indices) {
    if (indices.isEmpty) {
      return '';
    }
    return indices
        .map((final _AwkExpression expression) {
          return _valueToString(_evaluateExpression(expression));
        })
        .join(_subsep);
  }

  _AwkValue _readScalarVariable(String name) {
    return switch (name) {
      'FS' => _AwkValue.string(_fieldSeparator),
      'RS' => _AwkValue.string(_recordSeparator),
      'OFS' => _AwkValue.string(_outputFieldSeparator),
      'ORS' => _AwkValue.string(_outputRecordSeparator),
      'CONVFMT' => _AwkValue.string(_conversionFormat),
      'OFMT' => _AwkValue.string(_outputFormat),
      'SUBSEP' => _AwkValue.string(_subsep),
      'NF' => _AwkValue.number(_currentFields.length),
      'NR' => _AwkValue.number(_recordNumber),
      'FNR' => _AwkValue.number(_fileRecordNumber),
      'FILENAME' => _AwkValue.fromExternalString(_currentFileName),
      'RSTART' => _AwkValue.number(_matchStart),
      'RLENGTH' => _AwkValue.number(_matchLength),
      _ => _readVariable(name),
    };
  }

  _AwkValue _readVariable(String name) {
    if (program.functions.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use function `$name` in scalar context',
      );
    }
    final _AwkCallFrame? frame = _lookupFrame(name);
    if (frame != null) {
      if (frame.arrays.containsKey(name)) {
        throw DashAwkRuntimeException(
          'attempt to use array `$name` in scalar context',
        );
      }
      return frame.scalars[name] ?? const _AwkValue.uninitialized();
    }
    if (_arrays.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use array `$name` in scalar context',
      );
    }
    return _variables[name] ?? const _AwkValue.uninitialized();
  }

  _AwkValue _readField(int index) {
    if (index <= 0) {
      return _AwkValue.fromExternalString(_currentRecord);
    }
    if (index > _currentFields.length) {
      return const _AwkValue.string('');
    }
    return _currentFields[index - 1];
  }

  void _assignVariable(String name, _AwkValue value) {
    if (!_isAwkSpecialVariableName(name) &&
        program.functions.containsKey(name)) {
      throw DashAwkRuntimeException('attempt to assign to function `$name`');
    }
    final _AwkCallFrame? frame = _lookupFrame(name);
    if (frame != null) {
      if (frame.arrays.containsKey(name)) {
        throw DashAwkRuntimeException(
          'attempt to use array `$name` in scalar context',
        );
      }
      switch (name) {
        case 'FS':
          _fieldSeparator = _valueToString(value);
          return;
        case 'RS':
          _recordSeparator = _valueToString(value);
          return;
        case 'OFS':
          _outputFieldSeparator = _valueToString(value);
          return;
        case 'ORS':
          _outputRecordSeparator = _valueToString(value);
          return;
        case 'CONVFMT':
          _conversionFormat = _valueToString(value);
          return;
        case 'OFMT':
          _outputFormat = _valueToString(value);
          return;
        case 'SUBSEP':
          _subsep = _valueToString(value);
          return;
        default:
          frame.scalars[name] = value;
          return;
      }
    }
    if (_arrays.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use array `$name` in scalar context',
      );
    }
    switch (name) {
      case 'FS':
        _fieldSeparator = _valueToString(value);
      case 'RS':
        _recordSeparator = _valueToString(value);
      case 'OFS':
        _outputFieldSeparator = _valueToString(value);
      case 'ORS':
        _outputRecordSeparator = _valueToString(value);
      case 'CONVFMT':
        _conversionFormat = _valueToString(value);
      case 'OFMT':
        _outputFormat = _valueToString(value);
      case 'SUBSEP':
        _subsep = _valueToString(value);
      default:
        _variables[name] = value;
    }
  }

  LinkedHashMap<String, _AwkValue> _ensureArray(String name) {
    if (program.functions.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use function `$name` in array context',
      );
    }
    final _AwkCallFrame? frame = _lookupFrame(name);
    if (frame != null) {
      if (frame.scalars.containsKey(name)) {
        throw DashAwkRuntimeException(
          'attempt to use scalar `$name` in array context',
        );
      }
      return frame.arrays.putIfAbsent(
        name,
        LinkedHashMap<String, _AwkValue>.new,
      );
    }
    if (_variables.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use scalar `$name` in array context',
      );
    }
    return _arrays.putIfAbsent(name, LinkedHashMap<String, _AwkValue>.new);
  }

  _AwkValue _readArrayElement(String name, String key) {
    if (program.functions.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use function `$name` in array context',
      );
    }
    final LinkedHashMap<String, _AwkValue>? localArray = _lookupArray(name);
    if (localArray != null) {
      return localArray[key] ?? const _AwkValue.uninitialized();
    }
    if (_variables.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use scalar `$name` in array context',
      );
    }
    return _arrays[name]?[key] ?? const _AwkValue.uninitialized();
  }

  void _assignArrayElement(String name, String key, _AwkValue value) {
    _ensureArray(name)[key] = value;
  }

  LinkedHashMap<String, _AwkValue> _readArray(String name) {
    if (program.functions.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use function `$name` in array context',
      );
    }
    final LinkedHashMap<String, _AwkValue>? localArray = _lookupArray(name);
    if (localArray != null) {
      return localArray;
    }
    if (_variables.containsKey(name)) {
      throw DashAwkRuntimeException(
        'attempt to use scalar `$name` in array context',
      );
    }
    return _arrays.putIfAbsent(name, LinkedHashMap<String, _AwkValue>.new);
  }

  void _deleteArray(String name) {
    final _AwkCallFrame? frame = _lookupFrame(name);
    if (frame != null) {
      frame.scalars.remove(name);
      frame.arrays.remove(name);
      return;
    }
    _variables.remove(name);
    _arrays.remove(name);
  }

  void _deleteArrayElement(String name, String key) {
    _readArray(name).remove(key);
  }

  void _assignField(int index, _AwkValue value) {
    if (index <= 0) {
      _setRecord(_valueToString(value));
      return;
    }

    final List<_AwkValue> fields = List<_AwkValue>.from(_currentFields);
    while (fields.length < index) {
      fields.add(const _AwkValue.string(''));
    }
    fields[index - 1] = value;
    _currentFields = fields;
    _currentRecord = _currentFields
        .map((final _AwkValue field) => _valueToString(field))
        .join(_outputFieldSeparator);
  }

  void _setRecord(String record) {
    _currentRecord = record;
    _currentFields = _splitText(
      record,
      _fieldSeparator,
    ).map(_externalFieldValue).toList(growable: false);
  }

  List<String> _splitText(String text, String separator) {
    if (separator == ' ') {
      final String trimmed = text.trim();
      if (trimmed.isEmpty) {
        return const <String>[];
      }
      return trimmed.split(RegExp(r'\s+'));
    }
    if (separator.isEmpty) {
      return <String>[
        for (int index = 0; index < text.length; index += 1) text[index],
      ];
    }
    if (separator.length == 1) {
      final String effectiveSeparator = separator;
      if (_recordSeparator.isEmpty && effectiveSeparator != '\n') {
        return text.split(RegExp('${RegExp.escape(effectiveSeparator)}|\n'));
      }
      return text.split(effectiveSeparator);
    }
    try {
      final String pattern = _recordSeparator.isEmpty
          ? '(?:\n|${_translateAwkEreToDartPattern(separator)})'
          : _translateAwkEreToDartPattern(separator);
      return text.split(RegExp(pattern));
    } on FormatException catch (error) {
      throw DashAwkRuntimeException(
        'invalid field separator: ${error.message}',
      );
    }
  }

  String _substr(String text, int start, int length) {
    if (length <= 0 || text.isEmpty) {
      return '';
    }
    final int zeroBasedStart = start <= 1 ? 0 : start - 1;
    if (zeroBasedStart >= text.length) {
      return '';
    }
    final int end = (zeroBasedStart + length).clamp(0, text.length);
    return text.substring(zeroBasedStart, end);
  }

  _AwkValue _evaluateGetline({
    required _AwkAssignmentTarget? target,
    required _AwkExpression? source,
    required _AwkGetlineSourceMode sourceMode,
  }) {
    final _AwkRecordRead? record;
    try {
      record = switch (sourceMode) {
        _AwkGetlineSourceMode.currentInput => _readNextMainInputRecord(),
        _AwkGetlineSourceMode.file => _readNextRedirectRecord(
          _valueToString(_evaluateExpression(source!)),
        ),
        _AwkGetlineSourceMode.pipe => _readNextPipeInputRecord(
          _valueToString(_evaluateExpression(source!)),
        ),
      };
    } on DashAwkRuntimeException {
      return _AwkValue.number(-1);
    }
    if (record == null) {
      return _AwkValue.number(0);
    }

    if (target == null) {
      _setRecord(record.text);
    } else {
      _assignTarget(target, _externalVariableValue(record.text));
    }
    return _AwkValue.number(1);
  }

  _AwkRecordRead? _readNextRedirectRecord(String rawPath) {
    final String path = _resolveAwkPath(rawPath);
    final _AwkFileInputCursor cursor = _redirectInputs.putIfAbsent(path, () {
      try {
        return _AwkFileInputCursor(
          path: path,
          content: File(
            path,
          ).readAsStringSync(encoding: const Utf8Codec(allowMalformed: true)),
        );
      } on FileSystemException {
        throw DashAwkRuntimeException('cannot open $rawPath');
      }
    });
    final _AwkRecord? record = _nextRecord(cursor.content, cursor.offset);
    if (record == null) {
      return null;
    }
    cursor.offset = record.nextOffset;
    return _AwkRecordRead(record.text, rawPath, false);
  }

  _AwkRecordRead? _readNextPipeInputRecord(String command) {
    final _AwkPipeInputCursor cursor = _pipeInputs.putIfAbsent(command, () {
      try {
        final ProcessResult result = Process.runSync(
          '/bin/sh',
          <String>['-c', command],
          workingDirectory: workingDirectory,
          environment: processEnvironment,
          runInShell: false,
          stdoutEncoding: const Utf8Codec(allowMalformed: true),
          stderrEncoding: const Utf8Codec(allowMalformed: true),
        );
        final Object? stderr = result.stderr;
        if (stderr is String && stderr.isNotEmpty) {
          _stderrBuilder.add(utf8.encode(stderr));
        }
        return _AwkPipeInputCursor(
          command: command,
          content: (result.stdout as String?) ?? '',
          exitCode: result.exitCode,
        );
      } on ProcessException {
        throw DashAwkRuntimeException('cannot open pipe `$command`');
      }
    });
    final _AwkRecord? record = _nextRecord(cursor.content, cursor.offset);
    if (record == null) {
      return null;
    }
    cursor.offset = record.nextOffset;
    return _AwkRecordRead(record.text, command, false);
  }

  void _writeOutput(List<String> values, {_AwkOutputRedirect? redirect}) {
    final String text =
        '${values.join(_outputFieldSeparator)}$_outputRecordSeparator';
    _writeText(text, redirect: redirect);
  }

  void _writeFormatted(
    String format,
    List<_AwkValue> arguments, {
    _AwkOutputRedirect? redirect,
  }) {
    _writeText(_formatString(format, arguments), redirect: redirect);
  }

  String _formatString(String format, List<_AwkValue> arguments) {
    final StringBuffer buffer = StringBuffer();
    int argumentIndex = 0;
    for (int index = 0; index < format.length; index += 1) {
      final String character = format[index];
      if (character != '%') {
        buffer.write(character);
        continue;
      }
      if (index + 1 < format.length && format[index + 1] == '%') {
        buffer.write('%');
        index += 1;
        continue;
      }

      int cursor = index + 1;
      bool leftJustify = false;
      bool zeroPad = false;
      bool showSign = false;
      bool leadingSpace = false;
      bool alternateForm = false;
      while (cursor < format.length) {
        final String flag = format[cursor];
        if (flag == '-') {
          leftJustify = true;
          cursor += 1;
          continue;
        }
        if (flag == '0') {
          zeroPad = true;
          cursor += 1;
          continue;
        }
        if (flag == '+') {
          showSign = true;
          cursor += 1;
          continue;
        }
        if (flag == ' ') {
          leadingSpace = true;
          cursor += 1;
          continue;
        }
        if (flag == '#') {
          alternateForm = true;
          cursor += 1;
          continue;
        }
        break;
      }

      int? width;
      if (cursor < format.length && format[cursor] == '*') {
        width = argumentIndex < arguments.length
            ? arguments[argumentIndex++].numberValue.truncate()
            : 0;
        cursor += 1;
        if (width < 0) {
          leftJustify = true;
          width = -width;
        }
      } else {
        final StringBuffer widthBuffer = StringBuffer();
        while (cursor < format.length && _isDigit(format[cursor])) {
          widthBuffer.write(format[cursor]);
          cursor += 1;
        }
        if (widthBuffer.isNotEmpty) {
          width = int.parse(widthBuffer.toString());
        }
      }

      int? precision;
      if (cursor < format.length && format[cursor] == '.') {
        cursor += 1;
        if (cursor < format.length && format[cursor] == '*') {
          final int parsedPrecision = argumentIndex < arguments.length
              ? arguments[argumentIndex++].numberValue.truncate()
              : 0;
          precision = parsedPrecision < 0 ? null : parsedPrecision;
          cursor += 1;
        } else {
          final StringBuffer precisionBuffer = StringBuffer();
          while (cursor < format.length && _isDigit(format[cursor])) {
            precisionBuffer.write(format[cursor]);
            cursor += 1;
          }
          precision = precisionBuffer.isEmpty
              ? 0
              : int.parse(precisionBuffer.toString());
        }
      }

      if (cursor >= format.length) {
        buffer.write('%');
        break;
      }

      final String specifier = format[cursor];
      final _AwkValue value = argumentIndex < arguments.length
          ? arguments[argumentIndex++]
          : const _AwkValue.string('');
      buffer.write(
        _formatPrintfValue(
          specifier,
          value,
          width: width,
          precision: precision,
          leftJustify: leftJustify,
          zeroPad: zeroPad,
          showSign: showSign,
          leadingSpace: leadingSpace,
          alternateForm: alternateForm,
        ),
      );
      index = cursor;
    }
    return buffer.toString();
  }

  String _formatPrintfValue(
    String specifier,
    _AwkValue value, {
    required int? width,
    required int? precision,
    required bool leftJustify,
    required bool zeroPad,
    required bool showSign,
    required bool leadingSpace,
    required bool alternateForm,
  }) {
    String text;
    String prefix = '';
    final bool zeroPadAllowed = zeroPad && !leftJustify && precision == null;
    switch (specifier) {
      case 's':
        text = _valueToString(value);
        if (precision != null && precision < text.length) {
          text = text.substring(0, precision);
        }
      case 'd':
      case 'i':
        final int number = value.numberValue.truncate();
        text = _formatUnsignedIntegerDigits(
          number.abs(),
          radix: 10,
          precision: precision,
          allowEmptyOnZeroPrecision: true,
        );
        prefix = _signedPrefix(
          number,
          showSign: showSign,
          leadingSpace: leadingSpace,
        );
      case 'u':
        text = _formatUnsignedIntegerDigits(
          value.numberValue.truncate().toUnsigned(32),
          radix: 10,
          precision: precision,
          allowEmptyOnZeroPrecision: true,
        );
      case 'o':
        final int number = value.numberValue.truncate().toUnsigned(32);
        text = _formatUnsignedIntegerDigits(
          number,
          radix: 8,
          precision: precision,
          allowEmptyOnZeroPrecision: true,
        );
        if (alternateForm && (number != 0 || text.isEmpty)) {
          prefix = '0';
        }
      case 'x':
      case 'X':
        final int number = value.numberValue.truncate().toUnsigned(32);
        text = _formatUnsignedIntegerDigits(
          number,
          radix: 16,
          precision: precision,
          allowEmptyOnZeroPrecision: true,
          upperCase: specifier == 'X',
        );
        if (alternateForm && number != 0) {
          prefix = specifier == 'X' ? '0X' : '0x';
        }
      case 'f':
        text = value.numberValue.toStringAsFixed(precision ?? 6);
        if (alternateForm && precision == 0 && !text.contains('.')) {
          text = '$text.';
        }
        prefix = _floatingPrefix(
          value.numberValue,
          text: text,
          showSign: showSign,
          leadingSpace: leadingSpace,
        );
      case 'e':
      case 'E':
        text = _normalizeExponentWidth(
          value.numberValue.toStringAsExponential(precision ?? 6),
        );
        if (specifier == 'E') {
          text = text.toUpperCase();
        }
        if (alternateForm && precision == 0 && !text.contains('.')) {
          final int exponentIndex = text.indexOf(RegExp(r'[eE]'));
          if (exponentIndex == -1) {
            text = '$text.';
          } else {
            text =
                '${text.substring(0, exponentIndex)}.${text.substring(exponentIndex)}';
          }
        }
        prefix = _floatingPrefix(
          value.numberValue,
          text: text,
          showSign: showSign,
          leadingSpace: leadingSpace,
        );
      case 'g':
      case 'G':
        text = _formatGeneralNumber(
          value.numberValue,
          precision ?? 6,
          upperCase: specifier == 'G',
        );
        prefix = _floatingPrefix(
          value.numberValue,
          text: text,
          showSign: showSign,
          leadingSpace: leadingSpace,
        );
      case 'c':
        final String stringValue = _valueToString(value);
        if (stringValue.isNotEmpty && !value.prefersNumericComparison) {
          text = stringValue[0];
        } else {
          text = String.fromCharCode(value.numberValue.truncate());
        }
      default:
        text = _valueToString(value);
    }

    if (prefix.isEmpty && zeroPadAllowed && text.startsWith('-')) {
      prefix = '-';
      text = text.substring(1);
    }

    if (width != null && prefix.length + text.length < width) {
      final String padding =
          (zeroPadAllowed ? '0' : ' ') * (width - prefix.length - text.length);
      if (leftJustify) {
        text = '$prefix$text$padding';
      } else if (zeroPadAllowed) {
        text = '$prefix$padding$text';
      } else {
        text = '$padding$prefix$text';
      }
    } else {
      text = '$prefix$text';
    }
    return text;
  }

  String _formatUnsignedIntegerDigits(
    int value, {
    required int radix,
    required int? precision,
    required bool allowEmptyOnZeroPrecision,
    bool upperCase = false,
  }) {
    if (allowEmptyOnZeroPrecision && precision == 0 && value == 0) {
      return '';
    }
    String digits = value.toRadixString(radix);
    if (upperCase) {
      digits = digits.toUpperCase();
    }
    if (precision != null && digits.length < precision) {
      digits = '${'0' * (precision - digits.length)}$digits';
    }
    return digits;
  }

  String _signedPrefix(
    int number, {
    required bool showSign,
    required bool leadingSpace,
  }) {
    if (number < 0) {
      return '-';
    }
    if (showSign) {
      return '+';
    }
    if (leadingSpace) {
      return ' ';
    }
    return '';
  }

  String _floatingPrefix(
    double number, {
    required String text,
    required bool showSign,
    required bool leadingSpace,
  }) {
    if (text.startsWith('-')) {
      return '';
    }
    if (number.isNegative && number == 0) {
      return '';
    }
    if (showSign) {
      return '+';
    }
    if (leadingSpace) {
      return ' ';
    }
    return '';
  }

  void _writeText(String text, {_AwkOutputRedirect? redirect}) {
    if (redirect == null) {
      _stdoutBuilder.add(utf8.encode(text));
      return;
    }
    if (redirect.mode == _AwkOutputRedirectMode.pipe) {
      final String command = _valueToString(
        _evaluateExpression(redirect.target),
      );
      final _AwkOutputPipeState state = _outputPipes.putIfAbsent(
        command,
        () => _AwkOutputPipeState(
          command: command,
          tempFilePath: _createAwkPipeTempFilePath(),
        ),
      );
      try {
        File(
          state.tempFilePath,
        ).writeAsStringSync(text, mode: FileMode.append, encoding: utf8);
        state.hasPendingData = true;
      } on FileSystemException catch (error) {
        throw DashAwkRuntimeException(
          'cannot write pipe $command: ${error.message}',
        );
      }
      return;
    }
    final String rawPath = _valueToString(_evaluateExpression(redirect.target));
    final String path = _resolveAwkPath(rawPath);
    final _AwkOutputFileState state = _outputFiles.putIfAbsent(
      path,
      () => _AwkOutputFileState(),
    );
    final FileMode mode = switch (redirect.mode) {
      _AwkOutputRedirectMode.append => FileMode.append,
      _AwkOutputRedirectMode.overwrite =>
        state.wroteOnce ? FileMode.append : FileMode.write,
      _AwkOutputRedirectMode.pipe => FileMode.append,
    };
    try {
      File(path).writeAsStringSync(text, mode: mode, encoding: utf8);
      state.wroteOnce = true;
    } on FileSystemException catch (error) {
      throw DashAwkRuntimeException('cannot write $rawPath: ${error.message}');
    }
  }

  bool _evaluatePatternExpression(_AwkExpression expression) {
    if (expression case _AwkRegexLiteral(pattern: final RegExp pattern)) {
      return pattern.hasMatch(_currentRecord);
    }
    return _evaluateExpression(expression).isTruthy;
  }

  _AwkCallFrame? _lookupFrame(String name) {
    for (int index = _frames.length - 1; index >= 0; index -= 1) {
      final _AwkCallFrame frame = _frames[index];
      if (frame.localNames.contains(name)) {
        return frame;
      }
    }
    return null;
  }

  LinkedHashMap<String, _AwkValue>? _lookupArray(String name) {
    final _AwkCallFrame? frame = _lookupFrame(name);
    if (frame != null) {
      return frame.arrays[name];
    }
    return _arrays[name];
  }

  int _closeAwkHandle(String rawPath) {
    if (rawPath.isEmpty) {
      return _flushAllAwkOutputs();
    }
    final _AwkOutputPipeState? pipeState = _outputPipes.remove(rawPath);
    if (pipeState != null) {
      final int status = _drainOutputPipe(pipeState);
      pipeState.cleanup();
      return status;
    }
    final _AwkPipeInputCursor? pipeInput = _pipeInputs.remove(rawPath);
    if (pipeInput != null) {
      return pipeInput.exitCode;
    }
    final bool closedPath = _closeAwkPath(rawPath);
    return closedPath ? 0 : -1;
  }

  int _flushAwkHandle(String rawPath) {
    if (rawPath.isEmpty) {
      return _flushAllAwkOutputs();
    }
    if (_outputFiles.containsKey(_resolveAwkPath(rawPath))) {
      return 0;
    }
    final _AwkOutputPipeState? pipeState = _outputPipes[rawPath];
    if (pipeState != null) {
      return _drainOutputPipe(pipeState);
    }
    return -1;
  }

  int _flushAllAwkOutputs() {
    return _flushAllOutputPipes();
  }

  bool _closeAwkPath(String rawPath) {
    final String path = _resolveAwkPath(rawPath);
    final bool removedInput = _redirectInputs.remove(path) != null;
    final bool removedOutput = _outputFiles.remove(path) != null;
    return removedInput || removedOutput;
  }

  int _flushAllOutputPipes() {
    int status = 0;
    for (final _AwkOutputPipeState state in _outputPipes.values) {
      final int pipeStatus = _drainOutputPipe(state);
      if (pipeStatus != 0 && status == 0) {
        status = pipeStatus;
      }
    }
    return status;
  }

  void _cleanupOutputPipes() {
    for (final _AwkOutputPipeState state in _outputPipes.values) {
      state.cleanup();
    }
    _outputPipes.clear();
  }

  int _drainOutputPipe(_AwkOutputPipeState state) {
    if (!state.hasPendingData) {
      return 0;
    }
    final ProcessResult result = _runPipeCommand(
      state.command,
      stdinPath: state.tempFilePath,
    );
    final Object? stdout = result.stdout;
    if (stdout is String && stdout.isNotEmpty) {
      _stdoutBuilder.add(utf8.encode(stdout));
    }
    final Object? stderr = result.stderr;
    if (stderr is String && stderr.isNotEmpty) {
      _stderrBuilder.add(utf8.encode(stderr));
    }
    File(
      state.tempFilePath,
    ).writeAsStringSync('', mode: FileMode.write, encoding: utf8);
    state.hasPendingData = false;
    return result.exitCode == 0 ? 0 : result.exitCode;
  }

  ProcessResult _runPipeCommand(String command, {String? stdinPath}) {
    final String shellCommand = stdinPath == null
        ? command
        : '$command < ${_shellQuote(stdinPath)}';
    try {
      return Process.runSync(
        '/bin/sh',
        <String>['-c', shellCommand],
        workingDirectory: workingDirectory,
        environment: processEnvironment,
        runInShell: false,
        stdoutEncoding: const Utf8Codec(allowMalformed: true),
        stderrEncoding: const Utf8Codec(allowMalformed: true),
      );
    } on ProcessException catch (error) {
      throw DashAwkRuntimeException(
        'cannot run pipe `$command`: ${error.message}',
      );
    }
  }

  String _createAwkPipeTempFilePath() {
    final Directory directory = Directory.systemTemp.createTempSync(
      'dash-awk-pipe-',
    );
    final File file = File('${directory.path}/stdin.txt')..createSync();
    return file.path;
  }

  int _runSystemCommand(String command) {
    final ProcessResult result = Process.runSync(
      '/bin/sh',
      <String>['-c', command],
      workingDirectory: workingDirectory,
      environment: processEnvironment,
      runInShell: false,
    );
    final Object? systemStdout = result.stdout;
    if (systemStdout is String && systemStdout.isNotEmpty) {
      _stdoutBuilder.add(utf8.encode(systemStdout));
    }
    final Object? systemStderr = result.stderr;
    if (systemStderr is String && systemStderr.isNotEmpty) {
      _stderrBuilder.add(utf8.encode(systemStderr));
    }
    return result.exitCode;
  }

  String _resolveAwkPath(String rawPath) {
    if (rawPath.isEmpty) {
      return workingDirectory ?? Directory.current.path;
    }
    if (workingDirectory == null || _isAbsolutePath(rawPath)) {
      return File(rawPath).absolute.path;
    }
    return Uri.directory(workingDirectory!).resolve(rawPath).toFilePath();
  }

  void _skipCurrentInputFile() {
    final _AwkMainInputState? activeInput = _activeMainInput;
    if (activeInput == null) {
      return;
    }
    if (activeInput.fromStdin) {
      _stdinOffset = stdinContent.length;
    }
    _clearActiveMainInput();
  }

  void _initializeBuiltInArrays() {
    final LinkedHashMap<String, _AwkValue> argvValues =
        LinkedHashMap<String, _AwkValue>();
    for (int index = 0; index < argv.length; index += 1) {
      argvValues['$index'] = _AwkValue.fromExternalString(argv[index]);
    }
    _arrays['ARGV'] = argvValues;

    final LinkedHashMap<String, _AwkValue> environmentValues =
        LinkedHashMap<String, _AwkValue>();
    for (final MapEntry<String, String> entry
        in (processEnvironment ?? const <String, String>{}).entries) {
      environmentValues[entry.key] = _AwkValue.fromExternalString(entry.value);
    }
    _arrays['ENVIRON'] = environmentValues;
    _variables['ARGC'] = _AwkValue.number(argv.length);
  }

  String _valueToString(_AwkValue value, {bool forOutput = false}) {
    return switch (value.kind) {
      _AwkValueKind.uninitialized => '',
      _AwkValueKind.string || _AwkValueKind.numericString => value.text,
      _AwkValueKind.number => _formatNumberForContext(
        value.numericValue,
        forOutput: forOutput,
      ),
    };
  }

  String _formatNumberForContext(double value, {required bool forOutput}) {
    if (value.isNaN || value.isInfinite) {
      return value.toString();
    }
    if (value == value.truncateToDouble()) {
      return value.truncate().toString();
    }
    final String format = forOutput ? _outputFormat : _conversionFormat;
    try {
      return _formatString(format, <_AwkValue>[_AwkValue.number(value)]);
    } on Object {
      return _formatAwkNumber(value);
    }
  }

  _AwkValue _externalFieldValue(String value) {
    return _AwkValue.fromExternalString(value);
  }

  _AwkValue _externalVariableValue(String value) {
    return _AwkValue.fromExternalString(value);
  }
}

enum _AwkValueKind { uninitialized, string, number, numericString }

final class _AwkValue {
  const _AwkValue._({
    required this.kind,
    required this.text,
    required this.numericValue,
    this.regexValue,
  });

  const _AwkValue.uninitialized()
    : this._(kind: _AwkValueKind.uninitialized, text: '', numericValue: 0);

  const _AwkValue.string(String value)
    : this._(kind: _AwkValueKind.string, text: value, numericValue: 0);

  const _AwkValue.numericString(String value, double numericValue)
    : this._(
        kind: _AwkValueKind.numericString,
        text: value,
        numericValue: numericValue,
      );

  const _AwkValue.regex(String value, RegExp regex, bool matchesCurrentRecord)
    : this._(
        kind: _AwkValueKind.number,
        text: value,
        numericValue: matchesCurrentRecord ? 1 : 0,
        regexValue: regex,
      );

  factory _AwkValue.number(num value) {
    return _AwkValue._(
      kind: _AwkValueKind.number,
      text: '',
      numericValue: value.toDouble(),
    );
  }

  factory _AwkValue.boolean(bool value) {
    return _AwkValue.number(value ? 1 : 0);
  }

  factory _AwkValue.fromExternalString(String value) {
    final double? parsed = _tryParseNumber(value);
    if (parsed == null) {
      return _AwkValue.string(value);
    }
    return _AwkValue.numericString(value, parsed);
  }

  final _AwkValueKind kind;
  final String text;
  final double numericValue;
  final RegExp? regexValue;

  bool get isUninitialized => kind == _AwkValueKind.uninitialized;

  bool get isPureString => kind == _AwkValueKind.string;

  bool get prefersNumericComparison => kind != _AwkValueKind.string;

  double get numberValue => kind == _AwkValueKind.string
      ? (_tryParseNumber(text) ?? 0)
      : numericValue;

  String get fallbackStringValue => switch (kind) {
    _AwkValueKind.uninitialized => '',
    _AwkValueKind.string || _AwkValueKind.numericString => text,
    _AwkValueKind.number => _formatAwkNumber(numericValue),
  };

  bool get isTruthy => switch (kind) {
    _AwkValueKind.uninitialized => false,
    _AwkValueKind.number || _AwkValueKind.numericString => numericValue != 0,
    _AwkValueKind.string => text.isNotEmpty,
  };
}

final class _AwkRecord {
  const _AwkRecord(this.text, this.nextOffset);

  final String text;
  final int nextOffset;
}

final class _AwkReplacementResult {
  const _AwkReplacementResult(this.value, this.count);

  final String value;
  final int count;
}

final class _AwkRecordRead {
  const _AwkRecordRead(this.text, this.sourceName, this.fromMainInput);

  final String text;
  final String sourceName;
  final bool fromMainInput;
}

final class _AwkMainInputState {
  _AwkMainInputState({
    required this.name,
    required this.content,
    this.offset = 0,
    this.fromStdin = false,
  });

  final String name;
  final String content;
  final bool fromStdin;
  int offset;
}

final class _AwkFileInputCursor {
  _AwkFileInputCursor({required this.path, required this.content});

  final String path;
  final String content;
  int offset = 0;
}

final class _AwkPipeInputCursor {
  _AwkPipeInputCursor({
    required this.command,
    required this.content,
    required this.exitCode,
  });

  final String command;
  final String content;
  final int exitCode;
  int offset = 0;
}

final class _AwkOutputFileState {
  bool wroteOnce = false;
}

final class _AwkOutputPipeState {
  _AwkOutputPipeState({required this.command, required this.tempFilePath});

  final String command;
  final String tempFilePath;
  bool hasPendingData = false;

  void cleanup() {
    final File file = File(tempFilePath);
    if (file.existsSync()) {
      file.deleteSync();
    }
    final Directory directory = file.parent;
    if (directory.existsSync()) {
      directory.deleteSync();
    }
  }
}

sealed class _AwkLValue {
  const _AwkLValue();

  _AwkValue read();

  void write(_AwkValue value);
}

final class _AwkVariableLValue extends _AwkLValue {
  const _AwkVariableLValue(this.runtime, this.name);

  final _AwkRuntime runtime;
  final String name;

  @override
  _AwkValue read() => runtime._readVariable(name);

  @override
  void write(_AwkValue value) => runtime._assignVariable(name, value);
}

final class _AwkFieldLValue extends _AwkLValue {
  const _AwkFieldLValue(this.runtime, this.index);

  final _AwkRuntime runtime;
  final int index;

  @override
  _AwkValue read() => runtime._readField(index);

  @override
  void write(_AwkValue value) => runtime._assignField(index, value);
}

final class _AwkArrayLValue extends _AwkLValue {
  const _AwkArrayLValue(this.runtime, this.name, this.key);

  final _AwkRuntime runtime;
  final String name;
  final String key;

  @override
  _AwkValue read() => runtime._readArrayElement(name, key);

  @override
  void write(_AwkValue value) => runtime._assignArrayElement(name, key, value);
}

final class _AwkCallFrame {
  const _AwkCallFrame(this.localNames, this.scalars, this.arrays);

  final Set<String> localNames;
  final Map<String, _AwkValue> scalars;
  final Map<String, LinkedHashMap<String, _AwkValue>> arrays;
}

final class _AwkNextSignal implements Exception {
  const _AwkNextSignal();
}

final class _AwkNextFileSignal implements Exception {
  const _AwkNextFileSignal();
}

final class _AwkBreakSignal implements Exception {
  const _AwkBreakSignal();
}

final class _AwkContinueSignal implements Exception {
  const _AwkContinueSignal();
}

final class _AwkReturnSignal implements Exception {
  const _AwkReturnSignal(this.value);

  final _AwkValue value;
}

final class _AwkExitSignal implements Exception {
  const _AwkExitSignal(this.exitCode, {required this.fromEndRule});

  final int exitCode;
  final bool fromEndRule;
}

double _parseNumber(String source) {
  return double.tryParse(source.trim()) ?? 0;
}

double? _tryParseNumber(String source) {
  final String trimmed = source.trim();
  if (trimmed.isEmpty) {
    return null;
  }
  return double.tryParse(trimmed);
}

String _translateAwkEreToDartPattern(String source) {
  final StringBuffer buffer = StringBuffer();
  bool inBracketExpression = false;
  for (int index = 0; index < source.length; index += 1) {
    final String character = source[index];
    if (character == r'\' && index + 1 < source.length) {
      final String next = source[index + 1];
      if (_isOctalDigit(next)) {
        final StringBuffer digits = StringBuffer()..write(next);
        int cursor = index + 2;
        while (digits.length < 3 &&
            cursor < source.length &&
            _isOctalDigit(source[cursor])) {
          digits.write(source[cursor]);
          cursor += 1;
        }
        final int value = int.parse(digits.toString(), radix: 8);
        if (value != 0 && value <= 0xff) {
          buffer.write(RegExp.escape(String.fromCharCode(value)));
        } else {
          buffer.write(RegExp.escape('\\${digits.toString()}'));
        }
        index = cursor - 1;
        continue;
      }

      final String? escaped = switch (next) {
        'a' => '\x07',
        'b' => '\b',
        'f' => '\f',
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => '\v',
        '/' => '/',
        r'\' => r'\',
        _ => null,
      };
      if (escaped != null) {
        buffer.write(RegExp.escape(escaped));
        index += 1;
        continue;
      }

      if (!inBracketExpression && _isAwkEreSpecial(next)) {
        buffer.write(RegExp.escape(next));
        index += 1;
        continue;
      }

      buffer.write(RegExp.escape('\\$next'));
      index += 1;
      continue;
    }

    if (character == '[') {
      inBracketExpression = true;
    } else if (character == ']' && inBracketExpression) {
      inBracketExpression = false;
    }
    buffer.write(character);
  }
  return buffer.toString();
}

String _formatAwkNumber(double value) {
  if (value.isNaN || value.isInfinite) {
    return value.toString();
  }
  if (value == value.truncateToDouble()) {
    return value.truncate().toString();
  }
  return value.toString();
}

String _formatGeneralNumber(
  double value,
  int precision, {
  required bool upperCase,
}) {
  String text = _normalizeExponentWidth(
    value.toStringAsPrecision(precision <= 0 ? 1 : precision),
  );
  final int exponentIndex = text.indexOf(RegExp(r'[eE]'));
  if (exponentIndex == -1) {
    text = _trimTrailingFractionZeros(text);
  } else {
    final String mantissa = _trimTrailingFractionZeros(
      text.substring(0, exponentIndex),
    );
    final String exponent = text.substring(exponentIndex + 1);
    text = '$mantissa${upperCase ? 'E' : 'e'}$exponent';
  }
  return upperCase ? text.toUpperCase() : text;
}

String _normalizeExponentWidth(String value) {
  final RegExpMatch? match = RegExp(
    r'^(.+)([eE])([+-])(\d+)$',
  ).firstMatch(value);
  if (match == null) {
    return value;
  }
  final String digits = match.group(4)!;
  return '${match.group(1)}${match.group(2)}${match.group(3)}${digits.padLeft(2, '0')}';
}

String _trimTrailingFractionZeros(String value) {
  if (!value.contains('.')) {
    return value;
  }
  int end = value.length;
  while (end > 0 && value[end - 1] == '0') {
    end -= 1;
  }
  if (end > 0 && value[end - 1] == '.') {
    end -= 1;
  }
  return value.substring(0, end);
}

bool _isDigit(String character) {
  final int codeUnit = character.codeUnitAt(0);
  return codeUnit >= 48 && codeUnit <= 57;
}

bool _isAwkEreSpecial(String character) {
  switch (character) {
    case '.':
    case '[':
    case '(':
    case '*':
    case '+':
    case '?':
    case '{':
    case '|':
    case '^':
    case r'$':
      return true;
    default:
      return false;
  }
}

bool _isOctalDigit(String character) {
  final int codeUnit = character.codeUnitAt(0);
  return codeUnit >= 48 && codeUnit <= 55;
}

bool _isIdentifierStart(String character) {
  final int codeUnit = character.codeUnitAt(0);
  return (codeUnit >= 65 && codeUnit <= 90) ||
      (codeUnit >= 97 && codeUnit <= 122) ||
      codeUnit == 95;
}

bool _isIdentifierPart(String character) {
  return _isIdentifierStart(character) || _isDigit(character);
}

bool _isAwkReservedKeyword(String value) {
  const Set<String> keywords = <String>{
    'BEGIN',
    'END',
    'break',
    'continue',
    'delete',
    'do',
    'else',
    'exit',
    'for',
    'function',
    'if',
    'in',
    'next',
    'nextfile',
    'print',
    'printf',
    'return',
    'while',
  };
  return keywords.contains(value);
}

bool _isAwkSpecialVariableName(String value) {
  const Set<String> names = <String>{
    'ARGC',
    'ARGV',
    'CONVFMT',
    'ENVIRON',
    'FILENAME',
    'FNR',
    'FS',
    'NF',
    'NR',
    'OFMT',
    'OFS',
    'ORS',
    'RLENGTH',
    'RS',
    'RSTART',
    'SUBSEP',
  };
  return names.contains(value);
}

bool _isAwkBuiltinFunctionName(String value) {
  const Set<String> names = <String>{
    'atan2',
    'close',
    'cos',
    'exp',
    'fflush',
    'gsub',
    'index',
    'int',
    'length',
    'log',
    'match',
    'rand',
    'sin',
    'split',
    'sprintf',
    'sqrt',
    'srand',
    'sub',
    'substr',
    'system',
    'tolower',
    'toupper',
  };
  return names.contains(value);
}

bool _isAbsolutePath(String value) {
  if (value.isEmpty) {
    return false;
  }
  return value.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(value);
}

String _shellQuote(String value) {
  return "'${value.replaceAll("'", "'\"'\"'")}'";
}
