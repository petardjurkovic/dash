import 'ast.dart';
import 'error.dart';
import 'lexer.dart';
import 'token.dart';

Program parseDashProgram(
  String source, {
  Map<String, String> aliases = const <String, String>{},
  bool expandAliases = false,
}) {
  final String prepared = prepareDashSource(
    source,
    aliases: aliases,
    expandAliases: expandAliases,
  );
  return DashParser(prepared).parse();
}

String prepareDashSource(
  String source, {
  Map<String, String> aliases = const <String, String>{},
  bool expandAliases = false,
}) {
  if (!expandAliases || aliases.isEmpty) {
    return source;
  }

  String current = source;
  final Set<String> seen = <String>{current};
  for (int index = 0; index < 32; index += 1) {
    final _AliasExpansionPassResult result = _expandAliasPass(
      current,
      aliases: aliases,
    );
    if (!result.changed) {
      return current;
    }
    current = result.source;
    if (!seen.add(current)) {
      return current;
    }
  }

  return current;
}

final class DashParser {
  DashParser(String source)
    : _source = source,
      _tokens = DashLexer(source).tokenize();

  final String _source;
  final List<Token> _tokens;
  int _current = 0;
  static final RegExp _namePattern = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  Program parse() => Program(_parseStatementList(const <String>{}));

  List<Statement> _parseStatementList(
    Set<String> keywordTerminators, {
    Set<TokenType> tokenTerminators = const <TokenType>{},
  }) {
    final List<Statement> statements = <Statement>[];

    _skipSeparators();
    while (!_isAtEnd &&
        !_checkTerminator(
          keywordTerminators,
          tokenTerminators: tokenTerminators,
        )) {
      final int startOffset = _peek().offset;
      Statement statement = _parseStatement();
      final int endOffset = _peek().offset;
      if (_match(TokenType.ampersand)) {
        statement = BackgroundStatement(
          statement,
          source: _source.substring(startOffset, endOffset).trim(),
        );
      }
      statements.add(statement);
      _skipSeparators();
    }

    return statements;
  }

  Statement _parseStatement() => _parseAndOrStatement();

  Statement _parseAndOrStatement() {
    final Statement head = _parseUnaryStatement();
    final List<AndOrClause> clauses = <AndOrClause>[];

    while (true) {
      if (_match(TokenType.logicalAnd)) {
        clauses.add(
          AndOrClause(
            operator: AndOrOperator.andThen,
            statement: _parseUnaryStatement(),
          ),
        );
        continue;
      }

      if (_match(TokenType.logicalOr)) {
        clauses.add(
          AndOrClause(
            operator: AndOrOperator.orElse,
            statement: _parseUnaryStatement(),
          ),
        );
        continue;
      }

      break;
    }

    return clauses.isEmpty
        ? head
        : AndOrStatement(head: head, clauses: clauses);
  }

  Statement _parseUnaryStatement() {
    if (_matchKeyword('time')) {
      return _parseTimedStatement();
    }

    if (_match(TokenType.bang)) {
      return NegatedStatement(_parseUnaryStatement());
    }

    return _parsePrimaryStatement();
  }

  Statement _parsePrimaryStatement() {
    if (_check(TokenType.extendedTest)) {
      return ExtendedTestStatement(_advance().text ?? '');
    }

    if (_check(TokenType.arithmeticCommand)) {
      return ArithmeticStatement(_advance().text ?? '');
    }

    if (_startsFunctionDefinition()) {
      return _parseFunctionDefinition();
    }

    if (_matchKeyword('function')) {
      return _parseFunctionDefinition(keywordConsumed: true);
    }

    if (_matchKeyword('if')) {
      return _parseIfStatement();
    }

    if (_matchKeyword('for')) {
      return _parseForStatement();
    }

    if (_matchKeyword('select')) {
      return _parseSelectStatement();
    }

    if (_matchKeyword('case')) {
      return _parseCaseStatement();
    }

    if (_matchKeyword('until')) {
      return _parseUntilStatement();
    }

    if (_matchKeyword('while')) {
      return _parseWhileStatement();
    }

    if (_matchKeyword('coproc')) {
      return _parseCoprocessStatement(keywordOffset: _previous().offset);
    }

    if (_check(TokenType.openBrace)) {
      return _parseGroupStatement();
    }

    if (_check(TokenType.openParen)) {
      return _parseSubshellStatement();
    }

    return PipelineStatement(_parsePipeline());
  }

  TimedStatement _parseTimedStatement() {
    final bool posixFormat = _matchStaticWord('-p');
    return TimedStatement(_parseUnaryStatement(), posixFormat: posixFormat);
  }

  GroupStatement _parseGroupStatement() {
    _consume(TokenType.openBrace, 'Expected "{" to start command group');
    final Program body = Program(
      _parseStatementList(
        const <String>{},
        tokenTerminators: const <TokenType>{TokenType.closeBrace},
      ),
    );
    _consume(TokenType.closeBrace, 'Expected "}" to close command group');
    return GroupStatement(body);
  }

  SubshellStatement _parseSubshellStatement() {
    _consume(TokenType.openParen, 'Expected "(" to start subshell');
    final Program body = Program(
      _parseStatementList(
        const <String>{},
        tokenTerminators: const <TokenType>{TokenType.closeParen},
      ),
    );
    _consume(TokenType.closeParen, 'Expected ")" to close subshell');
    return SubshellStatement(body);
  }

  IfStatement _parseIfStatement() {
    final List<IfBranch> branches = <IfBranch>[
      _parseIfBranch(
        conditionTerminator: 'then',
        bodyTerminators: _ifTerminators,
      ),
    ];
    Program? elseBranch;

    while (_matchKeyword('elif')) {
      branches.add(
        _parseIfBranch(
          conditionTerminator: 'then',
          bodyTerminators: _ifTerminators,
        ),
      );
    }

    if (_matchKeyword('else')) {
      elseBranch = Program(_parseStatementList(const <String>{'fi'}));
    }

    _consumeKeyword('fi', 'Expected "fi" to close if statement');
    return IfStatement(branches: branches, elseBranch: elseBranch);
  }

  FunctionDefinition _parseFunctionDefinition({bool keywordConsumed = false}) {
    final String name = _consumeFunctionName();
    if (!keywordConsumed) {
      _consume(TokenType.openParen, 'Expected "(" after function name');
      _consume(TokenType.closeParen, 'Expected ")" after function name');
    } else if (_match(TokenType.openParen)) {
      _consume(TokenType.closeParen, 'Expected ")" after function name');
    }

    _skipSeparators();
    final Token openBrace = _consume(
      TokenType.openBrace,
      'Expected "{" to start function body',
    );
    final Program body = Program(
      _parseStatementList(
        const <String>{},
        tokenTerminators: const <TokenType>{TokenType.closeBrace},
      ),
    );
    final Token closeBrace = _consume(
      TokenType.closeBrace,
      'Expected "}" to close function body',
    );
    return FunctionDefinition(
      name: name,
      body: body,
      bodySource: _source.substring(
        openBrace.offset + openBrace.lexeme.length,
        closeBrace.offset,
      ),
    );
  }

  IfBranch _parseIfBranch({
    required String conditionTerminator,
    required Set<String> bodyTerminators,
  }) {
    final Program condition = Program(
      _parseStatementList(<String>{conditionTerminator}),
    );
    _consumeKeyword(
      conditionTerminator,
      'Expected "$conditionTerminator" after conditional block',
    );

    return IfBranch(
      condition: condition,
      body: Program(_parseStatementList(bodyTerminators)),
    );
  }

  Statement _parseForStatement() {
    if (_check(TokenType.arithmeticCommand)) {
      return _parseArithmeticForStatement();
    }

    final String variableName = _consumeIdentifier(
      'Expected loop variable after "for"',
    );
    final List<Word> items = <Word>[];
    bool usePositionalParameters = true;

    if (_matchKeyword('in')) {
      usePositionalParameters = false;
      while (!_isAtEnd &&
          !_checkKeyword('do') &&
          !_check(TokenType.semicolon)) {
        if (!_check(TokenType.word)) {
          throw DashSyntaxException(
            'Expected word in "for" list',
            offset: _peek().offset,
          );
        }

        items.add(_advance().word!);
      }
    }

    _skipSeparators();
    _consumeKeyword('do', 'Expected "do" after for loop header');

    final ForStatement statement = ForStatement(
      variableName: variableName,
      items: items,
      usePositionalParameters: usePositionalParameters,
      body: Program(_parseStatementList(const <String>{'done'})),
    );
    _consumeKeyword('done', 'Expected "done" to close for loop');
    return statement;
  }

  ArithmeticForStatement _parseArithmeticForStatement() {
    final Token arithmeticHeader = _consume(
      TokenType.arithmeticCommand,
      'Expected arithmetic for loop header',
    );
    final List<String> clauses = _splitArithmeticForClauses(
      arithmeticHeader.text ?? '',
      offset: arithmeticHeader.offset,
    );

    _skipSeparators();
    _consumeKeyword('do', 'Expected "do" after arithmetic for loop header');

    final ArithmeticForStatement statement = ArithmeticForStatement(
      initializerSource: clauses[0].trim(),
      conditionSource: clauses[1].trim(),
      updateSource: clauses[2].trim(),
      body: Program(_parseStatementList(const <String>{'done'})),
    );
    _consumeKeyword('done', 'Expected "done" to close for loop');
    return statement;
  }

  SelectStatement _parseSelectStatement() {
    final String variableName = _consumeIdentifier(
      'Expected loop variable after "select"',
    );
    final List<Word> items = <Word>[];
    bool usePositionalParameters = true;

    if (_matchKeyword('in')) {
      usePositionalParameters = false;
      while (!_isAtEnd &&
          !_checkKeyword('do') &&
          !_check(TokenType.semicolon)) {
        if (!_check(TokenType.word)) {
          throw DashSyntaxException(
            'Expected word in "select" list',
            offset: _peek().offset,
          );
        }

        items.add(_advance().word!);
      }
    }

    _skipSeparators();
    _consumeKeyword('do', 'Expected "do" after select loop header');

    final SelectStatement statement = SelectStatement(
      variableName: variableName,
      items: items,
      usePositionalParameters: usePositionalParameters,
      body: Program(_parseStatementList(const <String>{'done'})),
    );
    _consumeKeyword('done', 'Expected "done" to close select loop');
    return statement;
  }

  CoprocessStatement _parseCoprocessStatement({required int keywordOffset}) {
    String? name;
    if (_check(TokenType.word) &&
        _peek().word!.isStatic &&
        _namePattern.hasMatch(_peek().word!.staticText) &&
        _canUseCoprocessName()) {
      name = _advance().word!.staticText;
    }

    final Statement statement = _parseUnaryStatement();
    return CoprocessStatement(
      name: name,
      statement: statement,
      source: _source.substring(keywordOffset, _peek().offset).trim(),
    );
  }

  CaseStatement _parseCaseStatement() {
    if (!_check(TokenType.word)) {
      throw DashSyntaxException(
        'Expected word after "case"',
        offset: _peek().offset,
      );
    }

    final Word subject = _advance().word!;
    _consumeKeyword('in', 'Expected "in" after case subject');
    _skipSeparators();

    final List<CaseClause> clauses = <CaseClause>[];
    while (!_isAtEnd && !_checkKeyword('esac')) {
      clauses.add(_parseCaseClause());
      _skipSeparators();
    }

    _consumeKeyword('esac', 'Expected "esac" to close case statement');
    return CaseStatement(subject: subject, clauses: clauses);
  }

  CaseClause _parseCaseClause() {
    if (_match(TokenType.openParen)) {}

    final List<Word> patterns = <Word>[];
    if (!_check(TokenType.word)) {
      throw DashSyntaxException(
        'Expected case pattern',
        offset: _peek().offset,
      );
    }

    patterns.add(_advance().word!);
    while (_match(TokenType.pipe)) {
      if (!_check(TokenType.word)) {
        throw DashSyntaxException(
          'Expected pattern after "|" in case clause',
          offset: _peek().offset,
        );
      }
      patterns.add(_advance().word!);
    }

    _consume(TokenType.closeParen, 'Expected ")" after case pattern list');

    final Program body = Program(
      _parseStatementList(
        const <String>{'esac'},
        tokenTerminators: const <TokenType>{
          TokenType.doubleSemicolon,
          TokenType.semicolonAnd,
          TokenType.doubleSemicolonAnd,
        },
      ),
    );
    final CaseClauseTerminator terminator;
    if (_match(TokenType.doubleSemicolonAnd)) {
      terminator = CaseClauseTerminator.fallthroughPattern;
    } else if (_match(TokenType.semicolonAnd)) {
      terminator = CaseClauseTerminator.fallthroughBody;
    } else {
      _match(TokenType.doubleSemicolon);
      terminator = CaseClauseTerminator.stop;
    }
    return CaseClause(patterns: patterns, body: body, terminator: terminator);
  }

  UntilStatement _parseUntilStatement() {
    final Program condition = Program(
      _parseStatementList(const <String>{'do'}),
    );
    _consumeKeyword('do', 'Expected "do" after until condition');

    final UntilStatement statement = UntilStatement(
      condition: condition,
      body: Program(_parseStatementList(const <String>{'done'})),
    );
    _consumeKeyword('done', 'Expected "done" to close until loop');
    return statement;
  }

  WhileStatement _parseWhileStatement() {
    final Program condition = Program(
      _parseStatementList(const <String>{'do'}),
    );
    _consumeKeyword('do', 'Expected "do" after while condition');

    final WhileStatement statement = WhileStatement(
      condition: condition,
      body: Program(_parseStatementList(const <String>{'done'})),
    );
    _consumeKeyword('done', 'Expected "done" to close while loop');
    return statement;
  }

  Pipeline _parsePipeline() {
    final List<PipelineStage> stages = <PipelineStage>[_parsePipelineStage()];

    while (_match(TokenType.pipe)) {
      if (_isAtEnd || _check(TokenType.pipe) || _check(TokenType.semicolon)) {
        throw DashSyntaxException(
          'Expected command after pipe',
          offset: _peek().offset,
        );
      }

      stages.add(_parsePipelineStage());
    }

    return Pipeline(stages);
  }

  PipelineStage _parsePipelineStage() {
    if (_canStartStatementPipelineStage()) {
      return StatementPipelineStage(_parseUnaryStatement());
    }

    return CommandPipelineStage(_parseCommand());
  }

  SimpleCommand _parseCommand() {
    final List<CommandItem> items = <CommandItem>[];
    bool sawArgument = false;

    while (_canStartCommandItem(sawArgument: sawArgument)) {
      if (_arrayLiteralAllowed(items, sawArgument: sawArgument)) {
        final Assignment? arrayLiteralAssignment =
            _parseArrayLiteralAssignmentOrNull();
        if (arrayLiteralAssignment != null) {
          items.add(arrayLiteralAssignment);
          continue;
        }
      }

      if (_isRedirection(_peek().type)) {
        items.add(_parseRedirection());
        continue;
      }

      final Word word = _consumeCommandWord(sawArgument: sawArgument);
      final Assignment? assignment = sawArgument
          ? null
          : _AssignmentMatch.fromWord(word);

      if (assignment != null) {
        items.add(assignment);
        continue;
      }

      items.add(Argument(word));
      sawArgument = true;
    }

    if (items.isEmpty) {
      throw DashSyntaxException('Expected command', offset: _peek().offset);
    }

    return SimpleCommand(items);
  }

  bool _arrayLiteralAllowed(
    List<CommandItem> items, {
    required bool sawArgument,
  }) {
    if (!sawArgument) {
      return true;
    }

    for (final CommandItem item in items) {
      if (item case Argument(word: final Word word)) {
        return word.isStatic &&
            (word.staticText == 'declare' || word.staticText == 'local');
      }
    }

    return false;
  }

  Assignment? _parseArrayLiteralAssignmentOrNull() {
    if (!_check(TokenType.word) || _peekNext().type != TokenType.openParen) {
      return null;
    }

    final Word nameWord = _peek().word!;
    if (!nameWord.isStatic) {
      return null;
    }

    final String text = nameWord.staticText;
    final RegExpMatch? match = RegExp(
      r'^([A-Za-z_][A-Za-z0-9_]*)(\+)?=$',
    ).firstMatch(text);
    if (match == null) {
      return null;
    }

    _advance();
    _consume(TokenType.openParen, 'Expected "(" to start array literal');
    final ArrayLiteral literal = _parseArrayLiteral();
    _consume(TokenType.closeParen, 'Expected ")" to close array literal');
    return Assignment.arrayLiteral(
      name: match.group(1)!,
      arrayLiteral: literal,
      append: match.group(2) != null,
    );
  }

  ArrayLiteral _parseArrayLiteral() {
    final List<Word> elements = <Word>[];
    while (!_isAtEnd && !_check(TokenType.closeParen)) {
      if (_match(TokenType.semicolon)) {
        continue;
      }

      if (!_check(TokenType.word)) {
        throw DashSyntaxException(
          'Expected word in array literal',
          offset: _peek().offset,
        );
      }

      elements.add(_advance().word!);
    }

    return ArrayLiteral(elements);
  }

  Redirection _parseRedirection() {
    final Token operator = _advance();
    final int? fileDescriptor = operator.fileDescriptor;
    final String? allocatedFileDescriptorName =
        operator.allocatedFileDescriptorName;

    switch (operator.type) {
      case TokenType.redirectHereDoc:
      case TokenType.redirectHereDocStrip:
        if (!_check(TokenType.word)) {
          throw DashSyntaxException(
            'Expected here-document delimiter',
            offset: _peek().offset,
          );
        }

        final Word delimiter = _advance().word!;
        final Token bodyToken = _consume(
          TokenType.heredocBody,
          'Expected here-document body',
        );
        return Redirection(
          type: RedirectionType.hereDocument,
          fileDescriptor: fileDescriptor,
          allocatedFileDescriptorName: allocatedFileDescriptorName,
          target: delimiter,
          hereDocumentBody: bodyToken.text ?? '',
          expandHereDocument: bodyToken.expandHereDocument,
        );
      default:
        if (!_check(TokenType.word)) {
          throw DashSyntaxException(
            'Expected redirection target',
            offset: _peek().offset,
          );
        }

        final Word target = _advance().word!;
        return Redirection(
          type: _mapRedirection(operator.type),
          fileDescriptor: fileDescriptor,
          allocatedFileDescriptorName: allocatedFileDescriptorName,
          target: target,
        );
    }
  }

  Token _consume(TokenType type, String message) {
    if (_check(type)) {
      return _advance();
    }

    throw DashSyntaxException(message, offset: _peek().offset);
  }

  bool _match(TokenType type) {
    if (!_check(type)) {
      return false;
    }

    _current += 1;
    return true;
  }

  bool _check(TokenType type) => _peek().type == type;

  Token _advance() {
    if (!_isAtEnd) {
      _current += 1;
    }

    return _previous();
  }

  bool get _isAtEnd => _peek().type == TokenType.eof;

  Token _peek() => _tokens[_current];

  Token _previous() => _tokens[_current - 1];

  Token _peekNext() => _tokens[_current + 1];

  Token _peekAfterNext() => _tokens[_current + 2];

  bool _canStartCommandItem({required bool sawArgument}) =>
      _check(TokenType.word) ||
      _isRedirection(_peek().type) ||
      (sawArgument && _check(TokenType.bang));

  Word _consumeCommandWord({required bool sawArgument}) {
    if (_check(TokenType.word)) {
      return _advance().word!;
    }

    if (sawArgument && _check(TokenType.bang)) {
      _advance();
      if (_check(TokenType.word) &&
          _peek().word!.isStatic &&
          _peek().word!.staticText == '=') {
        _advance();
        return const Word(<WordPart>[LiteralPart('!=')]);
      }

      return const Word(<WordPart>[LiteralPart('!')]);
    }

    throw DashSyntaxException('Expected command word', offset: _peek().offset);
  }

  bool _isRedirection(TokenType type) =>
      type == TokenType.redirectInput ||
      type == TokenType.redirectHereDoc ||
      type == TokenType.redirectHereDocStrip ||
      type == TokenType.redirectHereString ||
      type == TokenType.redirectOutput ||
      type == TokenType.redirectClobberOutput ||
      type == TokenType.redirectAppend ||
      type == TokenType.redirectReadWrite ||
      type == TokenType.redirectDuplicateInput ||
      type == TokenType.redirectDuplicateOutput ||
      type == TokenType.redirectOutputAndError ||
      type == TokenType.redirectAppendOutputAndError;

  RedirectionType _mapRedirection(TokenType type) {
    return switch (type) {
      TokenType.redirectInput => RedirectionType.input,
      TokenType.redirectHereDoc => RedirectionType.hereDocument,
      TokenType.redirectHereDocStrip => RedirectionType.hereDocument,
      TokenType.redirectHereString => RedirectionType.hereString,
      TokenType.redirectOutput => RedirectionType.output,
      TokenType.redirectClobberOutput => RedirectionType.clobberOutput,
      TokenType.redirectAppend => RedirectionType.append,
      TokenType.redirectReadWrite => RedirectionType.readWrite,
      TokenType.redirectDuplicateInput => RedirectionType.duplicateInput,
      TokenType.redirectDuplicateOutput => RedirectionType.duplicateOutput,
      TokenType.redirectOutputAndError => RedirectionType.outputAndError,
      TokenType.redirectAppendOutputAndError =>
        RedirectionType.appendOutputAndError,
      _ => throw StateError('Unexpected redirection token: $type'),
    };
  }

  bool _checkKeyword(String keyword) {
    if (!_check(TokenType.word)) {
      return false;
    }

    final Word word = _peek().word!;
    return word.isStatic && word.staticText == keyword;
  }

  bool _checkStaticWord(String text) {
    if (!_check(TokenType.word)) {
      return false;
    }

    final Word word = _peek().word!;
    return word.isStatic && word.staticText == text;
  }

  bool _matchStaticWord(String text) {
    if (!_checkStaticWord(text)) {
      return false;
    }

    _current += 1;
    return true;
  }

  bool _matchKeyword(String keyword) {
    if (!_checkKeyword(keyword)) {
      return false;
    }

    _current += 1;
    return true;
  }

  void _consumeKeyword(String keyword, String message) {
    if (_matchKeyword(keyword)) {
      return;
    }

    throw DashSyntaxException(message, offset: _peek().offset);
  }

  String _consumeIdentifier(String message) {
    if (!_check(TokenType.word)) {
      throw DashSyntaxException(message, offset: _peek().offset);
    }

    final Word word = _advance().word!;
    if (!word.isStatic || !_namePattern.hasMatch(word.staticText)) {
      throw DashSyntaxException(message, offset: _previous().offset);
    }

    return word.staticText;
  }

  String _consumeFunctionName() =>
      _consumeIdentifier('Expected valid function name');

  bool _startsFunctionDefinition() {
    if (!_check(TokenType.word)) {
      return false;
    }

    final Word word = _peek().word!;
    if (!word.isStatic || !_namePattern.hasMatch(word.staticText)) {
      return false;
    }

    if (_current + 2 >= _tokens.length) {
      return false;
    }

    return _peekNext().type == TokenType.openParen &&
        _peekAfterNext().type == TokenType.closeParen;
  }

  bool _canUseCoprocessName() {
    if (_current + 1 >= _tokens.length) {
      return false;
    }

    final Token nextToken = _peekNext();
    if (nextToken.type == TokenType.extendedTest ||
        nextToken.type == TokenType.arithmeticCommand ||
        nextToken.type == TokenType.bang ||
        nextToken.type == TokenType.openBrace ||
        nextToken.type == TokenType.openParen) {
      return true;
    }

    if (nextToken.type != TokenType.word || nextToken.word == null) {
      return false;
    }

    final Word word = nextToken.word!;
    if (!word.isStatic) {
      return false;
    }

    return const <String>{
          'function',
          'if',
          'for',
          'select',
          'case',
          'until',
          'while',
          'coproc',
          'time',
        }.contains(word.staticText) ||
        (_current + 3 < _tokens.length &&
            nextToken.type == TokenType.word &&
            _peekAfterNext().type == TokenType.openParen &&
            _tokens[_current + 3].type == TokenType.closeParen);
  }

  bool _canStartStatementPipelineStage() {
    if (_check(TokenType.bang) ||
        _check(TokenType.extendedTest) ||
        _check(TokenType.arithmeticCommand) ||
        _check(TokenType.openBrace) ||
        _check(TokenType.openParen) ||
        _startsFunctionDefinition()) {
      return true;
    }

    if (!_check(TokenType.word)) {
      return false;
    }

    final Word word = _peek().word!;
    if (!word.isStatic) {
      return false;
    }

    return const <String>{
      'function',
      'if',
      'for',
      'select',
      'case',
      'until',
      'while',
      'coproc',
      'time',
    }.contains(word.staticText);
  }

  void _skipSeparators() {
    while (_match(TokenType.semicolon)) {}
  }

  bool _checkTerminator(
    Set<String> keywordTerminators, {
    Set<TokenType> tokenTerminators = const <TokenType>{},
  }) {
    if (tokenTerminators.contains(_peek().type)) {
      return true;
    }

    for (final String keyword in keywordTerminators) {
      if (_checkKeyword(keyword)) {
        return true;
      }
    }

    return false;
  }

  List<String> _splitArithmeticForClauses(
    String source, {
    required int offset,
  }) {
    final List<String> clauses = source.split(';');
    if (clauses.length != 3) {
      throw DashSyntaxException(
        'Expected arithmetic for clauses in the form "init; condition; update"',
        offset: offset,
      );
    }

    return clauses;
  }

  static const Set<String> _ifTerminators = <String>{'elif', 'else', 'fi'};
}

final class _AssignmentMatch {
  static Assignment? fromWord(Word word) {
    final StringBuffer leadingName = StringBuffer();
    final List<WordPart> subscriptParts = <WordPart>[];
    final List<WordPart> valueParts = <WordPart>[];
    bool inSubscript = false;
    bool sawEquals = false;
    bool append = false;
    bool sawNameCharacter = false;
    bool sawSubscript = false;

    for (final WordPart part in word.parts) {
      if (sawEquals) {
        valueParts.add(part);
        continue;
      }

      if (part is! LiteralPart) {
        if (!inSubscript) {
          return null;
        }
        subscriptParts.add(part);
        continue;
      }

      if (part.quoted) {
        if (!inSubscript) {
          return null;
        }
        if (part.text.isNotEmpty) {
          subscriptParts.add(part);
        }
        continue;
      }

      final String text = part.text;
      int index = 0;
      while (index < text.length) {
        if (sawEquals) {
          valueParts.add(LiteralPart(text.substring(index)));
          break;
        }

        if (inSubscript) {
          final int closeIndex = text.indexOf(']', index);
          if (closeIndex == -1) {
            if (index < text.length) {
              subscriptParts.add(LiteralPart(text.substring(index)));
            }
            break;
          }

          if (closeIndex > index) {
            subscriptParts.add(LiteralPart(text.substring(index, closeIndex)));
          }
          inSubscript = false;
          index = closeIndex + 1;
          continue;
        }

        final String char = text[index];
        if (_isNameBody(char)) {
          if (!sawNameCharacter && !_isNameStart(char)) {
            return null;
          }
          sawNameCharacter = true;
          leadingName.write(char);
          index += 1;
          continue;
        }

        if (char == '[') {
          if (!sawNameCharacter) {
            return null;
          }
          if (sawSubscript) {
            return null;
          }
          inSubscript = true;
          sawSubscript = true;
          index += 1;
          continue;
        }

        if (char == '=') {
          if (!sawNameCharacter) {
            return null;
          }
          sawEquals = true;
          index += 1;
          if (index < text.length) {
            valueParts.add(LiteralPart(text.substring(index)));
          }
          break;
        }

        if (char == '+' && index + 1 < text.length && text[index + 1] == '=') {
          if (!sawNameCharacter) {
            return null;
          }
          append = true;
          sawEquals = true;
          index += 2;
          if (index < text.length) {
            valueParts.add(LiteralPart(text.substring(index)));
          }
          break;
        }

        return null;
      }
    }

    if (!sawEquals ||
        inSubscript ||
        !sawNameCharacter ||
        (sawSubscript && subscriptParts.isEmpty)) {
      return null;
    }

    return Assignment.scalar(
      name: leadingName.toString(),
      subscript: subscriptParts.isEmpty ? null : Word(subscriptParts),
      append: append,
      value: valueParts.isEmpty
          ? const Word(<WordPart>[LiteralPart('')])
          : Word(valueParts),
    );
  }

  static bool _isNameStart(String value) =>
      (value.codeUnitAt(0) >= 65 && value.codeUnitAt(0) <= 90) ||
      (value.codeUnitAt(0) >= 97 && value.codeUnitAt(0) <= 122) ||
      value == '_';

  static bool _isNameBody(String value) =>
      _isNameStart(value) ||
      (value.codeUnitAt(0) >= 48 && value.codeUnitAt(0) <= 57);
}

_AliasExpansionPassResult _expandAliasPass(
  String source, {
  required Map<String, String> aliases,
}) {
  final List<Token> tokens = DashLexer(source).tokenize();
  final StringBuffer buffer = StringBuffer();
  int copyIndex = 0;
  bool commandPosition = true;
  bool expectingRedirectionTarget = false;
  bool changed = false;

  for (final Token token in tokens) {
    if (token.type == TokenType.eof) {
      continue;
    }

    final int tokenEnd = token.offset + token.lexeme.length;
    if (token.lexeme.isNotEmpty) {
      buffer.write(source.substring(copyIndex, token.offset));
    }

    if (expectingRedirectionTarget) {
      if (token.lexeme.isNotEmpty) {
        buffer.write(token.lexeme);
        copyIndex = tokenEnd;
      }
      expectingRedirectionTarget = false;
      continue;
    }

    if (_isAliasRedirectionToken(token.type)) {
      if (token.lexeme.isNotEmpty) {
        buffer.write(token.lexeme);
        copyIndex = tokenEnd;
      }
      expectingRedirectionTarget = true;
      continue;
    }

    if (token.type == TokenType.word && commandPosition) {
      final String? aliasName = _literalAliasCandidate(token.word);
      final String? replacement = aliasName == null ? null : aliases[aliasName];
      if (replacement != null) {
        buffer.write(replacement);
        copyIndex = tokenEnd;
        changed = true;
        commandPosition =
            replacement.isNotEmpty &&
            RegExp(r'[ \t\r\n]$').hasMatch(replacement);
        continue;
      }
    }

    if (token.lexeme.isNotEmpty) {
      buffer.write(token.lexeme);
      copyIndex = tokenEnd;
    }

    if (token.type == TokenType.word) {
      if (commandPosition) {
        final String? wordText = _literalAliasCandidate(token.word);
        commandPosition =
            wordText != null &&
            _aliasCommandContinuationWords.contains(wordText);
      } else {
        commandPosition = false;
      }
      continue;
    }

    if (token.type == TokenType.semicolon ||
        token.type == TokenType.doubleSemicolon ||
        token.type == TokenType.semicolonAnd ||
        token.type == TokenType.doubleSemicolonAnd ||
        token.type == TokenType.logicalAnd ||
        token.type == TokenType.logicalOr ||
        token.type == TokenType.pipe ||
        token.type == TokenType.ampersand ||
        token.type == TokenType.bang ||
        token.type == TokenType.closeParen ||
        token.type == TokenType.openParen ||
        token.type == TokenType.openBrace) {
      commandPosition = true;
      continue;
    }

    commandPosition = false;
  }

  buffer.write(source.substring(copyIndex));
  return _AliasExpansionPassResult(buffer.toString(), changed: changed);
}

bool _isAliasRedirectionToken(TokenType type) {
  switch (type) {
    case TokenType.redirectInput:
    case TokenType.redirectHereDoc:
    case TokenType.redirectHereDocStrip:
    case TokenType.redirectHereString:
    case TokenType.redirectOutput:
    case TokenType.redirectClobberOutput:
    case TokenType.redirectAppend:
    case TokenType.redirectReadWrite:
    case TokenType.redirectDuplicateInput:
    case TokenType.redirectDuplicateOutput:
    case TokenType.redirectOutputAndError:
    case TokenType.redirectAppendOutputAndError:
      return true;
    default:
      return false;
  }
}

String? _literalAliasCandidate(Word? word) {
  if (word == null) {
    return null;
  }

  final StringBuffer buffer = StringBuffer();
  for (final WordPart part in word.parts) {
    if (part is! LiteralPart || part.quoted) {
      return null;
    }
    buffer.write(part.text);
  }
  return buffer.toString();
}

const Set<String> _aliasCommandContinuationWords = <String>{
  'coproc',
  'do',
  'elif',
  'else',
  'if',
  'then',
  'time',
  'until',
  'while',
};

final class _AliasExpansionPassResult {
  const _AliasExpansionPassResult(this.source, {required this.changed});

  final String source;
  final bool changed;
}
