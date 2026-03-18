import 'ast.dart';

enum TokenType {
  word,
  extendedTest,
  arithmeticCommand,
  heredocBody,
  pipe,
  logicalOr,
  logicalAnd,
  ampersand,
  bang,
  semicolon,
  doubleSemicolon,
  semicolonAnd,
  doubleSemicolonAnd,
  openParen,
  closeParen,
  openBrace,
  closeBrace,
  redirectInput,
  redirectHereDoc,
  redirectHereDocStrip,
  redirectHereString,
  redirectOutput,
  redirectClobberOutput,
  redirectAppend,
  redirectReadWrite,
  redirectDuplicateInput,
  redirectDuplicateOutput,
  redirectOutputAndError,
  redirectAppendOutputAndError,
  eof,
}

final class Token {
  const Token(
    this.type, {
    this.word,
    this.lexeme = '',
    this.offset = 0,
    this.fileDescriptor,
    this.allocatedFileDescriptorName,
    this.text,
    this.expandHereDocument = false,
    this.stripLeadingTabs = false,
  });

  final TokenType type;
  final Word? word;
  final String lexeme;
  final int offset;
  final int? fileDescriptor;
  final String? allocatedFileDescriptorName;
  final String? text;
  final bool expandHereDocument;
  final bool stripLeadingTabs;
}
