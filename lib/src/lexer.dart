import 'ast.dart';
import 'error.dart';
import 'token.dart';

final class DashLexer {
  DashLexer(this.source);

  final String source;
  int _index = 0;
  bool _awaitingHereDocumentDelimiter = false;
  bool _pendingHereDocumentStripLeadingTabs = false;
  final List<_PendingHereDocument> _pendingHereDocuments =
      <_PendingHereDocument>[];

  static Word parseFragment(String source) {
    final DashLexer lexer = DashLexer(source);
    final Word word = lexer._readWord(stopAtWordBoundary: false);
    if (!lexer._isAtEnd) {
      throw DashSyntaxException(
        'Unexpected trailing input in expansion fragment',
        offset: lexer._index,
      );
    }

    return word;
  }

  static Word parseHereDocumentBody(String source) {
    final DashLexer lexer = DashLexer(source);
    final Word word = lexer._readHereDocumentExpansionWord();
    if (!lexer._isAtEnd) {
      throw DashSyntaxException(
        'Unexpected trailing input in here-document body',
        offset: lexer._index,
      );
    }

    return word;
  }

  static Word parseDoubleQuotedFragment(String source) {
    final DashLexer lexer = DashLexer(source);
    final Word word = lexer._readDoubleQuotedContentWord();
    if (!lexer._isAtEnd) {
      throw DashSyntaxException(
        'Unexpected trailing input in double-quoted fragment',
        offset: lexer._index,
      );
    }

    return word;
  }

  List<Token> tokenize() {
    final List<Token> tokens = <Token>[];

    while (!_isAtEnd) {
      final String char = _peek();

      if (_isInlineWhitespace(char)) {
        _index += 1;
        continue;
      }

      if (_isNewline(char)) {
        final int newlineOffset = _index;
        _consumeNewline();
        if (_pendingHereDocuments.isNotEmpty) {
          _consumeHereDocuments(tokens);
        }
        tokens.add(
          Token(TokenType.semicolon, lexeme: ';', offset: newlineOffset),
        );
        continue;
      }

      if (char == '#') {
        _skipComment();
        continue;
      }

      if (_canStartExtendedTest()) {
        tokens.add(_readExtendedTestToken());
        continue;
      }

      if (_startsWith('((')) {
        tokens.add(_readArithmeticCommandToken());
        continue;
      }

      if (_canStartProcessSubstitutionWord()) {
        final int start = _index;
        final Word word = _readWord();
        tokens.add(
          Token(
            TokenType.word,
            word: word,
            lexeme: source.substring(start, _index),
            offset: start,
          ),
        );
        continue;
      }

      final Token? redirection = _readRedirectionTokenOrNull();
      if (redirection != null) {
        tokens.add(redirection);
        if (redirection.type == TokenType.redirectHereDoc ||
            redirection.type == TokenType.redirectHereDocStrip) {
          _awaitingHereDocumentDelimiter = true;
          _pendingHereDocumentStripLeadingTabs = redirection.stripLeadingTabs;
        }
        continue;
      }

      if (char == '|') {
        if (_index + 1 < source.length && source[_index + 1] == '|') {
          tokens.add(Token(TokenType.logicalOr, lexeme: '||', offset: _index));
          _index += 2;
          continue;
        }

        tokens.add(Token(TokenType.pipe, lexeme: '|', offset: _index));
        _index += 1;
        continue;
      }

      if (char == '&') {
        if (_index + 1 < source.length && source[_index + 1] == '&') {
          tokens.add(Token(TokenType.logicalAnd, lexeme: '&&', offset: _index));
          _index += 2;
          continue;
        }

        tokens.add(Token(TokenType.ampersand, lexeme: '&', offset: _index));
        _index += 1;
        continue;
      }

      if (char == '!') {
        tokens.add(Token(TokenType.bang, lexeme: '!', offset: _index));
        _index += 1;
        continue;
      }

      if (char == '(') {
        tokens.add(Token(TokenType.openParen, lexeme: '(', offset: _index));
        _index += 1;
        continue;
      }

      if (char == ')') {
        tokens.add(Token(TokenType.closeParen, lexeme: ')', offset: _index));
        _index += 1;
        continue;
      }

      if (char == '{' && _isStandaloneOpenBrace()) {
        tokens.add(Token(TokenType.openBrace, lexeme: '{', offset: _index));
        _index += 1;
        continue;
      }

      if (char == '}' && _isStandaloneCloseBrace()) {
        tokens.add(Token(TokenType.closeBrace, lexeme: '}', offset: _index));
        _index += 1;
        continue;
      }

      if (char == ';') {
        if (_startsWith(';;&')) {
          tokens.add(
            Token(TokenType.doubleSemicolonAnd, lexeme: ';;&', offset: _index),
          );
          _index += 3;
          continue;
        }
        if (_startsWith(';&')) {
          tokens.add(
            Token(TokenType.semicolonAnd, lexeme: ';&', offset: _index),
          );
          _index += 2;
          continue;
        }
        if (_index + 1 < source.length && source[_index + 1] == ';') {
          tokens.add(
            Token(TokenType.doubleSemicolon, lexeme: ';;', offset: _index),
          );
          _index += 2;
          continue;
        }

        tokens.add(Token(TokenType.semicolon, lexeme: ';', offset: _index));
        _index += 1;
        continue;
      }

      final int start = _index;
      final Word word = _readWord();
      tokens.add(
        Token(
          TokenType.word,
          word: word,
          lexeme: source.substring(start, _index),
          offset: start,
        ),
      );
      if (_awaitingHereDocumentDelimiter) {
        _pendingHereDocuments.add(
          _buildPendingHereDocument(
            word,
            insertionIndex: tokens.length,
            stripLeadingTabs: _pendingHereDocumentStripLeadingTabs,
          ),
        );
        _awaitingHereDocumentDelimiter = false;
        _pendingHereDocumentStripLeadingTabs = false;
      }
    }

    if (_pendingHereDocuments.isNotEmpty) {
      throw DashSyntaxException(
        'Unterminated here-document',
        offset: _pendingHereDocuments.first.offset,
      );
    }

    tokens.add(Token(TokenType.eof, offset: _index));

    return tokens;
  }

  bool _canStartExtendedTest() {
    if (!_startsWith('[[')) {
      return false;
    }

    if (_index + 2 >= source.length) {
      return true;
    }

    final String next = source[_index + 2];
    return _isInlineWhitespace(next) ||
        _isNewline(next) ||
        next == '!' ||
        next == '(' ||
        next == r'$' ||
        next == '"' ||
        next == "'" ||
        next == r'\';
  }

  Token _readExtendedTestToken() {
    final int start = _index;
    int scan = _index + 2;
    bool inSingleQuotes = false;
    bool inDoubleQuotes = false;
    bool escaped = false;

    while (scan < source.length) {
      final String char = source[scan];

      if (escaped) {
        escaped = false;
        scan += 1;
        continue;
      }

      if (inSingleQuotes) {
        if (char == "'") {
          inSingleQuotes = false;
        }
        scan += 1;
        continue;
      }

      if (inDoubleQuotes) {
        if (char == r'\') {
          escaped = true;
          scan += 1;
          continue;
        }

        if (char == '"') {
          inDoubleQuotes = false;
          scan += 1;
          continue;
        }

        if (char == r'$') {
          scan = _skipExpansionAt(scan);
          continue;
        }

        scan += 1;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        scan += 1;
        continue;
      }

      if (char == "'") {
        inSingleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == '"') {
        inDoubleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == r'$') {
        scan = _skipExpansionAt(scan);
        continue;
      }

      if (char == ']' && scan + 1 < source.length && source[scan + 1] == ']') {
        final String body = source.substring(_index + 2, scan);
        _index = scan + 2;
        return Token(
          TokenType.extendedTest,
          lexeme: source.substring(start, _index),
          offset: start,
          text: body,
        );
      }

      scan += 1;
    }

    throw DashSyntaxException('Unterminated [[ conditional', offset: start);
  }

  Token _readArithmeticCommandToken() {
    final int start = _index;
    final int close = _scanArithmeticBodyEnd(_index + 2, offset: start);
    final String body = source.substring(_index + 2, close);
    _index = close + 2;
    return Token(
      TokenType.arithmeticCommand,
      lexeme: source.substring(start, _index),
      offset: start,
      text: body,
    );
  }

  Word _readWord({bool stopAtWordBoundary = true}) {
    final List<WordPart> parts = <WordPart>[];
    final StringBuffer literalBuffer = StringBuffer();
    bool currentLiteralQuoted = false;
    bool sawQuotedSyntax = false;

    void flushLiteral() {
      if (literalBuffer.length == 0) {
        return;
      }

      parts.add(
        LiteralPart(literalBuffer.toString(), quoted: currentLiteralQuoted),
      );
      literalBuffer.clear();
      currentLiteralQuoted = false;
    }

    void appendLiteral(String value, {required bool quoted}) {
      if (literalBuffer.length > 0 && currentLiteralQuoted != quoted) {
        flushLiteral();
      }

      currentLiteralQuoted = quoted;
      literalBuffer.write(value);
    }

    while (!_isAtEnd) {
      final String char = _peek();

      if (_canReadProcessSubstitutionAtCurrentIndex()) {
        flushLiteral();
        parts.add(_readProcessSubstitution());
        continue;
      }

      if (stopAtWordBoundary && _isWordBoundary(char)) {
        break;
      }

      if (_startsWith(r"$'")) {
        sawQuotedSyntax = true;
        appendLiteral(_readAnsiCStringLiteral(), quoted: true);
        continue;
      }

      if (_startsWith(r'$"')) {
        sawQuotedSyntax = true;
        flushLiteral();
        parts.add(_readLocaleTranslation());
        continue;
      }

      if (char == r'\') {
        _index += 1;
        if (_isAtEnd) {
          throw DashSyntaxException(
            'Trailing escape in word',
            offset: _index - 1,
          );
        }

        appendLiteral(_advance(), quoted: false);
        continue;
      }

      if (char == "'") {
        sawQuotedSyntax = true;
        _index += 1;
        while (!_isAtEnd && _peek() != "'") {
          appendLiteral(_advance(), quoted: true);
        }

        if (_isAtEnd) {
          throw DashSyntaxException(
            'Unterminated single-quoted string',
            offset: _index,
          );
        }

        _index += 1;
        continue;
      }

      if (char == '"') {
        sawQuotedSyntax = true;
        _readDoubleQuotedLiteral(
          parts: parts,
          flushLiteral: flushLiteral,
          appendLiteral: appendLiteral,
        );
        continue;
      }

      final WordPart? expansion = _readExpansionOrNull(quoted: false);
      if (expansion != null) {
        flushLiteral();
        parts.add(expansion);
        continue;
      }

      appendLiteral(_advance(), quoted: false);
    }

    flushLiteral();

    if (parts.isEmpty) {
      return Word(<WordPart>[LiteralPart('', quoted: sawQuotedSyntax)]);
    }

    return Word(parts);
  }

  Word _readDoubleQuotedContentWord() {
    final List<WordPart> parts = <WordPart>[];
    final StringBuffer literalBuffer = StringBuffer();

    void flushLiteral() {
      if (literalBuffer.isEmpty) {
        return;
      }
      parts.add(LiteralPart(literalBuffer.toString(), quoted: true));
      literalBuffer.clear();
    }

    void appendLiteral(String value, {required bool quoted}) {
      if (quoted) {
        literalBuffer.write(value);
        return;
      }
      flushLiteral();
      parts.add(LiteralPart(value, quoted: false));
    }

    while (!_isAtEnd) {
      final String quotedChar = _peek();

      if (quotedChar == r'\') {
        _index += 1;
        if (_isAtEnd) {
          throw DashSyntaxException(
            'Trailing escape in double-quoted string',
            offset: _index - 1,
          );
        }

        final String escaped = _advance();
        if (escaped == '\n' || escaped == '\r') {
          continue;
        }

        if (escaped == r'$' || escaped == '"' || escaped == r'\') {
          appendLiteral(escaped, quoted: true);
          continue;
        }

        appendLiteral(r'\', quoted: true);
        appendLiteral(escaped, quoted: true);
        continue;
      }

      final WordPart? expansion = _readExpansionOrNull(quoted: true);
      if (expansion != null) {
        flushLiteral();
        parts.add(expansion);
        continue;
      }

      appendLiteral(_advance(), quoted: true);
    }

    flushLiteral();

    if (parts.isEmpty) {
      return const Word(<WordPart>[LiteralPart('', quoted: true)]);
    }

    return Word(parts);
  }

  void _readDoubleQuotedLiteral({
    required List<WordPart> parts,
    required void Function() flushLiteral,
    required void Function(String value, {required bool quoted}) appendLiteral,
  }) {
    _index += 1;
    while (!_isAtEnd && _peek() != '"') {
      final String quotedChar = _peek();

      if (quotedChar == r'\') {
        _index += 1;
        if (_isAtEnd) {
          throw DashSyntaxException(
            'Trailing escape in double-quoted string',
            offset: _index - 1,
          );
        }

        final String escaped = _advance();
        if (escaped == '\n' || escaped == '\r') {
          continue;
        }

        if (escaped == r'$' || escaped == '"' || escaped == r'\') {
          appendLiteral(escaped, quoted: true);
          continue;
        }

        appendLiteral(r'\', quoted: true);
        appendLiteral(escaped, quoted: true);
        continue;
      }

      final WordPart? expansion = _readExpansionOrNull(quoted: true);
      if (expansion != null) {
        flushLiteral();
        parts.add(expansion);
        continue;
      }

      appendLiteral(_advance(), quoted: true);
    }

    if (_isAtEnd) {
      throw DashSyntaxException(
        'Unterminated double-quoted string',
        offset: _index,
      );
    }

    _index += 1;
  }

  LocaleTranslationPart _readLocaleTranslation() {
    final int start = _index;
    final int scan = _scanLocaleDoubleQuoteEnd(start);
    final String body = source.substring(_index + 2, scan - 1);
    _index = scan;
    return LocaleTranslationPart(body);
  }

  Word _readHereDocumentExpansionWord() {
    final List<WordPart> parts = <WordPart>[];
    final StringBuffer literalBuffer = StringBuffer();

    void flushLiteral() {
      if (literalBuffer.isEmpty) {
        return;
      }

      parts.add(LiteralPart(literalBuffer.toString()));
      literalBuffer.clear();
    }

    while (!_isAtEnd) {
      final String char = _peek();
      if (char == r'\') {
        if (_index + 1 >= source.length) {
          literalBuffer.write(_advance());
          continue;
        }

        final String next = source[_index + 1];
        if (next == r'$' || next == r'\') {
          _index += 2;
          literalBuffer.write(next);
          continue;
        }

        if (_isNewline(next)) {
          _index += 2;
          if (next == '\r' && !_isAtEnd && _peek() == '\n') {
            _index += 1;
          }
          continue;
        }

        literalBuffer.write(_advance());
        continue;
      }

      final WordPart? expansion = _readExpansionOrNull(quoted: false);
      if (expansion != null) {
        flushLiteral();
        parts.add(expansion);
        continue;
      }

      literalBuffer.write(_advance());
    }

    flushLiteral();

    if (parts.isEmpty) {
      return Word(<WordPart>[const LiteralPart('')]);
    }

    return Word(parts);
  }

  WordPart? _readExpansionOrNull({required bool quoted}) {
    if (_peek() != r'$' || _index + 1 >= source.length) {
      return null;
    }

    if (source[_index + 1] == '{') {
      return _readParameterExpansion(quoted: quoted);
    }

    if (source[_index + 1] == '(') {
      if (_index + 2 < source.length && source[_index + 2] == '(') {
        return _readArithmeticExpansion(quoted: quoted);
      }
      return _readCommandSubstitution(quoted: quoted);
    }

    return _readVariableOrNull(quoted: quoted);
  }

  ProcessSubstitutionPart _readProcessSubstitution() {
    final int start = _index;
    final ProcessSubstitutionKind kind = _peek() == '<'
        ? ProcessSubstitutionKind.input
        : ProcessSubstitutionKind.output;
    final int scan = _scanProcessSubstitutionEnd(start);
    final String body = source.substring(_index + 2, scan - 1);
    _index = scan;
    return ProcessSubstitutionPart(body, kind: kind);
  }

  VariablePart? _readVariableOrNull({required bool quoted}) {
    if (_peek() != r'$' || _index + 1 >= source.length) {
      return null;
    }

    final String next = source[_index + 1];
    if (next == '{') {
      return null;
    }

    if (next == '?') {
      _index += 2;
      return VariablePart('?', quoted: quoted);
    }

    if (next == '@' || next == '*' || next == '#') {
      _index += 2;
      return VariablePart(next, quoted: quoted);
    }

    if (_isDigit(next)) {
      _index += 2;
      return VariablePart(next, quoted: quoted);
    }

    if (!_isVariableStart(next)) {
      return null;
    }

    final int start = _index + 1;
    int end = start + 1;
    while (end < source.length && _isVariableBody(source[end])) {
      end += 1;
    }

    final String name = source.substring(start, end);
    _index = end;
    return VariablePart(name, quoted: quoted);
  }

  ParameterExpansionPart _readParameterExpansion({required bool quoted}) {
    final int start = _index;
    final int scan = _scanParameterExpansionEnd(start);
    final String body = source.substring(_index + 2, scan - 1);
    _index = scan;
    return ParameterExpansionPart(body, quoted: quoted);
  }

  CommandSubstitutionPart _readCommandSubstitution({required bool quoted}) {
    final int start = _index;
    final int scan = _scanCommandSubstitutionEnd(_index);
    final String body = source.substring(_index + 2, scan - 1);
    _index = scan;
    if (body.isEmpty && start + 2 == scan - 1) {
      return CommandSubstitutionPart('', quoted: quoted);
    }
    return CommandSubstitutionPart(body, quoted: quoted);
  }

  ArithmeticExpansionPart _readArithmeticExpansion({required bool quoted}) {
    final int start = _index;
    final int close = _scanArithmeticBodyEnd(_index + 3, offset: start);
    final String body = source.substring(_index + 3, close);
    _index = close + 2;
    if (body.isEmpty && start + 3 == close) {
      return ArithmeticExpansionPart('', quoted: quoted);
    }
    return ArithmeticExpansionPart(body, quoted: quoted);
  }

  int _scanParameterExpansionEnd(int start) {
    int scan = start + 2;
    int depth = 1;
    bool inSingleQuotes = false;
    bool inDoubleQuotes = false;
    bool escaped = false;

    while (scan < source.length) {
      final String char = source[scan];

      if (escaped) {
        escaped = false;
        scan += 1;
        continue;
      }

      if (inSingleQuotes) {
        if (char == "'") {
          inSingleQuotes = false;
        }
        scan += 1;
        continue;
      }

      if (inDoubleQuotes) {
        if (char == r'\') {
          escaped = true;
          scan += 1;
          continue;
        }

        if (char == '"') {
          inDoubleQuotes = false;
          scan += 1;
          continue;
        }

        if (char == r'$') {
          scan = _skipExpansionAt(scan);
          continue;
        }

        if (char == '}') {
          depth -= 1;
          scan += 1;
          if (depth == 0) {
            return scan;
          }
          continue;
        }

        scan += 1;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        scan += 1;
        continue;
      }

      if (char == "'") {
        inSingleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == '"') {
        inDoubleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == r'$') {
        scan = _skipExpansionAt(scan);
        continue;
      }

      if ((char == '<' || char == '>') &&
          scan + 1 < source.length &&
          source[scan + 1] == '(') {
        scan = _scanProcessSubstitutionEnd(scan);
        continue;
      }

      if (char == '}') {
        depth -= 1;
        scan += 1;
        if (depth == 0) {
          return scan;
        }
        continue;
      }

      scan += 1;
    }

    throw DashSyntaxException(
      'Unterminated parameter expansion',
      offset: start,
    );
  }

  int _scanProcessSubstitutionEnd(int start) {
    int scan = start + 2;
    int depth = 1;
    bool inSingleQuotes = false;
    bool inDoubleQuotes = false;
    bool escaped = false;

    while (scan < source.length) {
      final String char = source[scan];

      if (escaped) {
        escaped = false;
        scan += 1;
        continue;
      }

      if (inSingleQuotes) {
        if (char == "'") {
          inSingleQuotes = false;
        }
        scan += 1;
        continue;
      }

      if (inDoubleQuotes) {
        if (char == r'\') {
          escaped = true;
          scan += 1;
          continue;
        }

        if (char == '"') {
          inDoubleQuotes = false;
        }
        scan += 1;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        scan += 1;
        continue;
      }

      if (char == "'") {
        inSingleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == '"') {
        inDoubleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == r'$') {
        scan = _skipExpansionAt(scan);
        continue;
      }

      if ((char == '<' || char == '>') &&
          scan + 1 < source.length &&
          source[scan + 1] == '(') {
        depth += 1;
        scan += 2;
        continue;
      }

      if (char == ')') {
        depth -= 1;
        scan += 1;
        if (depth == 0) {
          return scan;
        }
        continue;
      }

      scan += 1;
    }

    throw DashSyntaxException(
      'Unterminated process substitution',
      offset: start,
    );
  }

  int _scanCommandSubstitutionEnd(int start) {
    int scan = start + 2;
    int depth = 1;
    bool inSingleQuotes = false;
    bool inDoubleQuotes = false;
    bool escaped = false;

    while (scan < source.length) {
      final String char = source[scan];

      if (escaped) {
        escaped = false;
        scan += 1;
        continue;
      }

      if (inSingleQuotes) {
        if (char == "'") {
          inSingleQuotes = false;
        }
        scan += 1;
        continue;
      }

      if (inDoubleQuotes) {
        if (char == r'\') {
          escaped = true;
          scan += 1;
          continue;
        }

        if (char == '"') {
          inDoubleQuotes = false;
          scan += 1;
          continue;
        }

        if (char == r'$' &&
            scan + 1 < source.length &&
            source[scan + 1] == '(') {
          depth += 1;
          scan += 2;
          continue;
        }

        scan += 1;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        scan += 1;
        continue;
      }

      if (char == "'") {
        inSingleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == '"') {
        inDoubleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == r'$' && scan + 1 < source.length && source[scan + 1] == '(') {
        depth += 1;
        scan += 2;
        continue;
      }

      if ((char == '<' || char == '>') &&
          scan + 1 < source.length &&
          source[scan + 1] == '(') {
        depth += 1;
        scan += 2;
        continue;
      }

      if (char == ')') {
        depth -= 1;
        scan += 1;
        if (depth == 0) {
          return scan;
        }
        continue;
      }

      scan += 1;
    }

    throw DashSyntaxException(
      'Unterminated command substitution',
      offset: start,
    );
  }

  int _scanArithmeticBodyEnd(int start, {required int offset}) {
    int scan = start;
    int parenthesisDepth = 0;
    bool inSingleQuotes = false;
    bool inDoubleQuotes = false;
    bool escaped = false;

    while (scan < source.length) {
      final String char = source[scan];

      if (escaped) {
        escaped = false;
        scan += 1;
        continue;
      }

      if (inSingleQuotes) {
        if (char == "'") {
          inSingleQuotes = false;
        }
        scan += 1;
        continue;
      }

      if (inDoubleQuotes) {
        if (char == r'\') {
          escaped = true;
          scan += 1;
          continue;
        }

        if (char == '"') {
          inDoubleQuotes = false;
        }
        scan += 1;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        scan += 1;
        continue;
      }

      if (char == "'") {
        inSingleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == '"') {
        inDoubleQuotes = true;
        scan += 1;
        continue;
      }

      if (char == r'$') {
        scan = _skipExpansionAt(scan);
        continue;
      }

      if (char == '(') {
        parenthesisDepth += 1;
        scan += 1;
        continue;
      }

      if (char == ')') {
        if (parenthesisDepth > 0) {
          parenthesisDepth -= 1;
          scan += 1;
          continue;
        }

        if (scan + 1 < source.length && source[scan + 1] == ')') {
          return scan;
        }
      }

      scan += 1;
    }

    throw DashSyntaxException(
      'Unterminated arithmetic expression',
      offset: offset,
    );
  }

  int _skipExpansionAt(int start) {
    if (start + 1 >= source.length || source[start] != r'$') {
      return start + 1;
    }

    final String next = source[start + 1];
    if (next == '{') {
      return _scanParameterExpansionEnd(start);
    }

    if (next == '(') {
      if (start + 2 < source.length && source[start + 2] == '(') {
        return _scanArithmeticBodyEnd(start + 3, offset: start) + 2;
      }
      return _scanCommandSubstitutionEnd(start);
    }

    if (next == "'") {
      return _scanAnsiCStringLiteralEnd(start);
    }

    if (next == '"') {
      return _scanLocaleDoubleQuoteEnd(start);
    }

    if (next == '?' || next == '@' || next == '*' || next == '#') {
      return start + 2;
    }

    if (_isDigit(next)) {
      return start + 2;
    }

    if (!_isVariableStart(next)) {
      return start + 1;
    }

    int end = start + 2;
    while (end < source.length && _isVariableBody(source[end])) {
      end += 1;
    }
    return end;
  }

  int _scanAnsiCStringLiteralEnd(int start) {
    int scan = start + 2;
    bool escaped = false;

    while (scan < source.length) {
      final String char = source[scan];
      if (escaped) {
        escaped = false;
        scan += 1;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        scan += 1;
        continue;
      }

      if (char == "'") {
        return scan + 1;
      }

      scan += 1;
    }

    throw DashSyntaxException(
      'Unterminated ANSI-C quoted string',
      offset: start,
    );
  }

  int _scanLocaleDoubleQuoteEnd(int start) {
    int scan = start + 2;
    bool escaped = false;

    while (scan < source.length) {
      final String char = source[scan];
      if (escaped) {
        escaped = false;
        scan += 1;
        continue;
      }

      if (char == r'\') {
        escaped = true;
        scan += 1;
        continue;
      }

      if (char == r'$') {
        scan = _skipExpansionAt(scan);
        continue;
      }

      if (char == '"') {
        return scan + 1;
      }

      scan += 1;
    }

    throw DashSyntaxException(
      'Unterminated locale-quoted string',
      offset: start,
    );
  }

  bool _startsWith(String value) =>
      _index + value.length <= source.length &&
      source.substring(_index, _index + value.length) == value;

  bool _canStartProcessSubstitutionWord() =>
      _startsWith('<(') || _startsWith('>(');

  bool _canReadProcessSubstitutionAtCurrentIndex() =>
      _startsWith('<(') || _startsWith('>(');

  void _skipComment() {
    while (!_isAtEnd && !_isNewline(_peek())) {
      _index += 1;
    }
  }

  Token? _readRedirectionTokenOrNull() {
    if (_isAtEnd) {
      return null;
    }

    final int start = _index;
    int scan = _index;
    int? fileDescriptor;
    String? allocatedFileDescriptorName;

    if (_peek() == '&') {
      if (_index + 1 >= source.length || source[_index + 1] != '>') {
        return null;
      }

      if (_index + 2 < source.length && source[_index + 2] == '>') {
        _index += 3;
        return Token(
          TokenType.redirectAppendOutputAndError,
          lexeme: source.substring(start, _index),
          offset: start,
        );
      }

      _index += 2;
      return Token(
        TokenType.redirectOutputAndError,
        lexeme: source.substring(start, _index),
        offset: start,
      );
    }

    if (_peek() == '{') {
      final int nameStart = _index + 1;
      if (nameStart >= source.length || !_isVariableStart(source[nameStart])) {
        return null;
      }

      scan = nameStart + 1;
      while (scan < source.length && _isVariableBody(source[scan])) {
        scan += 1;
      }

      if (scan >= source.length || source[scan] != '}') {
        return null;
      }

      if (scan + 1 >= source.length ||
          (source[scan + 1] != '<' && source[scan + 1] != '>')) {
        return null;
      }

      allocatedFileDescriptorName = source.substring(nameStart, scan);
      scan += 1;
    }

    if (allocatedFileDescriptorName == null && _isDigit(_peek())) {
      while (scan < source.length && _isDigit(source[scan])) {
        scan += 1;
      }

      if (scan >= source.length ||
          (source[scan] != '<' && source[scan] != '>')) {
        return null;
      }

      fileDescriptor = int.parse(source.substring(_index, scan));
    } else if (allocatedFileDescriptorName == null &&
        _peek() != '<' &&
        _peek() != '>') {
      return null;
    }

    final String operatorChar = source[scan];
    if (operatorChar == '<') {
      if (scan + 1 < source.length && source[scan + 1] == '>') {
        _index = scan + 2;
        return Token(
          TokenType.redirectReadWrite,
          lexeme: source.substring(start, _index),
          offset: start,
          fileDescriptor: fileDescriptor,
          allocatedFileDescriptorName: allocatedFileDescriptorName,
        );
      }

      if (scan + 2 < source.length &&
          source[scan + 1] == '<' &&
          source[scan + 2] == '<') {
        _index = scan + 3;
        return Token(
          TokenType.redirectHereString,
          lexeme: source.substring(start, _index),
          offset: start,
          fileDescriptor: fileDescriptor,
          allocatedFileDescriptorName: allocatedFileDescriptorName,
        );
      }

      if (scan + 2 < source.length &&
          source[scan + 1] == '<' &&
          source[scan + 2] == '-') {
        _index = scan + 3;
        return Token(
          TokenType.redirectHereDocStrip,
          lexeme: source.substring(start, _index),
          offset: start,
          fileDescriptor: fileDescriptor,
          allocatedFileDescriptorName: allocatedFileDescriptorName,
          stripLeadingTabs: true,
        );
      }

      if (scan + 1 < source.length && source[scan + 1] == '<') {
        _index = scan + 2;
        return Token(
          TokenType.redirectHereDoc,
          lexeme: source.substring(start, _index),
          offset: start,
          fileDescriptor: fileDescriptor,
          allocatedFileDescriptorName: allocatedFileDescriptorName,
        );
      }

      if (scan + 1 < source.length && source[scan + 1] == '&') {
        _index = scan + 2;
        return Token(
          TokenType.redirectDuplicateInput,
          lexeme: source.substring(start, _index),
          offset: start,
          fileDescriptor: fileDescriptor,
          allocatedFileDescriptorName: allocatedFileDescriptorName,
        );
      }

      _index = scan + 1;
      return Token(
        TokenType.redirectInput,
        lexeme: source.substring(start, _index),
        offset: start,
        fileDescriptor: fileDescriptor,
        allocatedFileDescriptorName: allocatedFileDescriptorName,
      );
    }

    if (scan + 1 < source.length && source[scan + 1] == '&') {
      _index = scan + 2;
      return Token(
        TokenType.redirectDuplicateOutput,
        lexeme: source.substring(start, _index),
        offset: start,
        fileDescriptor: fileDescriptor,
        allocatedFileDescriptorName: allocatedFileDescriptorName,
      );
    }

    if (scan + 1 < source.length && source[scan + 1] == '|') {
      _index = scan + 2;
      return Token(
        TokenType.redirectClobberOutput,
        lexeme: source.substring(start, _index),
        offset: start,
        fileDescriptor: fileDescriptor,
        allocatedFileDescriptorName: allocatedFileDescriptorName,
      );
    }

    if (scan + 1 < source.length && source[scan + 1] == '>') {
      _index = scan + 2;
      return Token(
        TokenType.redirectAppend,
        lexeme: source.substring(start, _index),
        offset: start,
        fileDescriptor: fileDescriptor,
        allocatedFileDescriptorName: allocatedFileDescriptorName,
      );
    }

    _index = scan + 1;
    return Token(
      TokenType.redirectOutput,
      lexeme: source.substring(start, _index),
      offset: start,
      fileDescriptor: fileDescriptor,
      allocatedFileDescriptorName: allocatedFileDescriptorName,
    );
  }

  _PendingHereDocument _buildPendingHereDocument(
    Word delimiterWord, {
    required int insertionIndex,
    bool stripLeadingTabs = false,
  }) {
    final StringBuffer delimiter = StringBuffer();
    bool expandBody = true;

    for (final WordPart part in delimiterWord.parts) {
      if (part is! LiteralPart) {
        throw DashSyntaxException(
          'Unsupported here-document delimiter expansion',
          offset: _index,
        );
      }

      delimiter.write(part.text);
      if (part.quoted) {
        expandBody = false;
      }
    }

    return _PendingHereDocument(
      delimiter: delimiter.toString(),
      expandBody: expandBody,
      insertionIndex: insertionIndex,
      offset: _index,
      stripLeadingTabs: stripLeadingTabs,
    );
  }

  void _consumeHereDocuments(List<Token> tokens) {
    int insertedCount = 0;
    for (final _PendingHereDocument pending in _pendingHereDocuments) {
      final _HereDocumentBody hereDocumentBody = _readHereDocumentBody(
        pending.delimiter,
        offset: pending.offset,
        stripLeadingTabs: pending.stripLeadingTabs,
      );
      tokens.insert(
        pending.insertionIndex + insertedCount,
        Token(
          TokenType.heredocBody,
          offset: hereDocumentBody.offset,
          text: hereDocumentBody.text,
          expandHereDocument: pending.expandBody,
        ),
      );
      insertedCount += 1;
    }

    _pendingHereDocuments.clear();
  }

  _HereDocumentBody _readHereDocumentBody(
    String delimiter, {
    required int offset,
    required bool stripLeadingTabs,
  }) {
    final int bodyOffset = _index;
    final StringBuffer buffer = StringBuffer();

    while (true) {
      if (_isAtEnd) {
        throw DashSyntaxException('Unterminated here-document', offset: offset);
      }

      final int lineStart = _index;
      while (!_isAtEnd && !_isNewline(_peek())) {
        _index += 1;
      }

      final String line = source.substring(lineStart, _index);
      final String processedLine = stripLeadingTabs
          ? _stripLeadingTabs(line)
          : line;
      final bool hasNewline = !_isAtEnd;
      if (processedLine == delimiter) {
        if (hasNewline) {
          _consumeNewline();
        }
        return _HereDocumentBody(text: buffer.toString(), offset: bodyOffset);
      }

      buffer.write(processedLine);
      if (hasNewline) {
        final int newlineStart = _index;
        _consumeNewline();
        buffer.write(source.substring(newlineStart, _index));
        continue;
      }

      throw DashSyntaxException('Unterminated here-document', offset: offset);
    }
  }

  void _consumeNewline() {
    if (_peek() == '\r') {
      _index += 1;
      if (!_isAtEnd && _peek() == '\n') {
        _index += 1;
      }
      return;
    }

    _index += 1;
  }

  String _advance() {
    final String value = source[_index];
    _index += 1;
    return value;
  }

  String _peek() => source[_index];

  bool get _isAtEnd => _index >= source.length;

  bool _isInlineWhitespace(String value) => value == ' ' || value == '\t';

  bool _isNewline(String value) => value == '\n' || value == '\r';

  bool _isWordBoundary(String value) =>
      _isInlineWhitespace(value) ||
      _isNewline(value) ||
      value == '|' ||
      value == '&' ||
      value == '!' ||
      value == '(' ||
      value == ')' ||
      value == '<' ||
      value == '>' ||
      value == ';';

  bool _isStandaloneOpenBrace() {
    if (_peek() != '{') {
      return false;
    }

    if (_index + 1 >= source.length) {
      return true;
    }

    final String next = source[_index + 1];
    return _isInlineWhitespace(next) ||
        _isNewline(next) ||
        next == ';' ||
        next == '|' ||
        next == '&' ||
        next == '}';
  }

  bool _isStandaloneCloseBrace() {
    if (_peek() != '}') {
      return false;
    }

    final bool previousIsBoundary =
        _index == 0 ||
        _isInlineWhitespace(source[_index - 1]) ||
        _isNewline(source[_index - 1]) ||
        source[_index - 1] == ';' ||
        source[_index - 1] == '{';
    if (!previousIsBoundary) {
      return false;
    }

    if (_index + 1 >= source.length) {
      return true;
    }

    final String next = source[_index + 1];
    return _isInlineWhitespace(next) ||
        _isNewline(next) ||
        next == ';' ||
        next == '|' ||
        next == '&' ||
        next == ')' ||
        next == '(';
  }

  bool _isVariableStart(String value) =>
      (value.codeUnitAt(0) >= 65 && value.codeUnitAt(0) <= 90) ||
      (value.codeUnitAt(0) >= 97 && value.codeUnitAt(0) <= 122) ||
      value == '_';

  bool _isVariableBody(String value) =>
      _isVariableStart(value) ||
      (value.codeUnitAt(0) >= 48 && value.codeUnitAt(0) <= 57);

  bool _isDigit(String value) =>
      value.codeUnitAt(0) >= 48 && value.codeUnitAt(0) <= 57;

  bool _isOctalDigit(String value) =>
      value.codeUnitAt(0) >= 48 && value.codeUnitAt(0) <= 55;

  bool _isHexDigit(String value) =>
      _isDigit(value) ||
      (value.codeUnitAt(0) >= 65 && value.codeUnitAt(0) <= 70) ||
      (value.codeUnitAt(0) >= 97 && value.codeUnitAt(0) <= 102);

  String _readAnsiCStringLiteral() {
    final int start = _index;
    _index += 2;
    final StringBuffer buffer = StringBuffer();

    while (!_isAtEnd) {
      final String char = _advance();
      if (char == "'") {
        return buffer.toString();
      }

      if (char != r'\') {
        buffer.write(char);
        continue;
      }

      if (_isAtEnd) {
        throw DashSyntaxException(
          'Trailing escape in ANSI-C quoted string',
          offset: _index - 1,
        );
      }

      buffer.write(_decodeAnsiCEscape());
    }

    throw DashSyntaxException(
      'Unterminated ANSI-C quoted string',
      offset: start,
    );
  }

  String _decodeAnsiCEscape() {
    final String escape = _advance();
    switch (escape) {
      case 'a':
        return '\x07';
      case 'b':
        return '\b';
      case 'e':
      case 'E':
        return '\x1B';
      case 'f':
        return '\f';
      case 'n':
        return '\n';
      case 'r':
        return '\r';
      case 't':
        return '\t';
      case 'v':
        return '\x0B';
      case r'\':
      case "'":
      case '"':
      case '?':
        return escape;
      case 'c':
        if (_isAtEnd) {
          return '';
        }
        final String control = _advance();
        if (control == '?') {
          return String.fromCharCode(0x7F);
        }
        return String.fromCharCode(control.toUpperCase().codeUnitAt(0) & 0x1F);
      case 'x':
        final String hex = _readDigits(
          predicate: _isHexDigit,
          maxCount: 2,
        );
        if (hex.isEmpty) {
          return r'\x';
        }
        return _decodeAnsiCodePointOrLiteral(
          escape,
          hex,
          radix: 16,
        );
      case 'u':
        final String shortUnicode = _readDigits(
          predicate: _isHexDigit,
          maxCount: 4,
        );
        if (shortUnicode.isEmpty) {
          return r'\u';
        }
        return _decodeAnsiCodePointOrLiteral(
          escape,
          shortUnicode,
          radix: 16,
        );
      case 'U':
        final String longUnicode = _readDigits(
          predicate: _isHexDigit,
          maxCount: 8,
        );
        if (longUnicode.isEmpty) {
          return r'\U';
        }
        return _decodeAnsiCodePointOrLiteral(
          escape,
          longUnicode,
          radix: 16,
        );
      default:
        if (_isOctalDigit(escape)) {
          final String octal =
              '$escape${_readDigits(predicate: _isOctalDigit, maxCount: 2)}';
          return String.fromCharCode(int.parse(octal, radix: 8));
        }
        return '\\$escape';
    }
  }

  String _decodeAnsiCodePointOrLiteral(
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

  String _readDigits({
    required bool Function(String value) predicate,
    required int maxCount,
  }) {
    final StringBuffer buffer = StringBuffer();
    while (!_isAtEnd && buffer.length < maxCount && predicate(_peek())) {
      buffer.write(_advance());
    }
    return buffer.toString();
  }

  String _stripLeadingTabs(String value) {
    int index = 0;
    while (index < value.length && value[index] == '\t') {
      index += 1;
    }
    return value.substring(index);
  }
}

final class _PendingHereDocument {
  const _PendingHereDocument({
    required this.delimiter,
    required this.expandBody,
    required this.insertionIndex,
    required this.offset,
    required this.stripLeadingTabs,
  });

  final String delimiter;
  final bool expandBody;
  final int insertionIndex;
  final int offset;
  final bool stripLeadingTabs;
}

final class _HereDocumentBody {
  const _HereDocumentBody({required this.text, required this.offset});

  final String text;
  final int offset;
}
