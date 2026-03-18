final class Program {
  const Program(this.statements);

  final List<Statement> statements;

  bool get isEmpty => statements.isEmpty;
}

sealed class Statement {
  const Statement();
}

enum AndOrOperator { andThen, orElse }

final class PipelineStatement extends Statement {
  const PipelineStatement(this.pipeline);

  final Pipeline pipeline;
}

final class AndOrStatement extends Statement {
  const AndOrStatement({required this.head, required this.clauses});

  final Statement head;
  final List<AndOrClause> clauses;
}

final class AndOrClause {
  const AndOrClause({required this.operator, required this.statement});

  final AndOrOperator operator;
  final Statement statement;
}

final class NegatedStatement extends Statement {
  const NegatedStatement(this.statement);

  final Statement statement;
}

final class GroupStatement extends Statement {
  const GroupStatement(this.body);

  final Program body;
}

final class SubshellStatement extends Statement {
  const SubshellStatement(this.body);

  final Program body;
}

final class BackgroundStatement extends Statement {
  const BackgroundStatement(this.statement, {this.source = ''});

  final Statement statement;
  final String source;
}

final class TimedStatement extends Statement {
  const TimedStatement(this.statement, {this.posixFormat = false});

  final Statement statement;
  final bool posixFormat;
}

final class ExtendedTestStatement extends Statement {
  const ExtendedTestStatement(this.source);

  final String source;
}

final class ArithmeticStatement extends Statement {
  const ArithmeticStatement(this.source);

  final String source;
}

final class IfStatement extends Statement {
  const IfStatement({required this.branches, this.elseBranch});

  final List<IfBranch> branches;
  final Program? elseBranch;
}

final class FunctionDefinition extends Statement {
  const FunctionDefinition({
    required this.name,
    required this.body,
    this.bodySource = '',
  });

  final String name;
  final Program body;
  final String bodySource;
}

final class IfBranch {
  const IfBranch({required this.condition, required this.body});

  final Program condition;
  final Program body;
}

final class WhileStatement extends Statement {
  const WhileStatement({required this.condition, required this.body});

  final Program condition;
  final Program body;
}

final class UntilStatement extends Statement {
  const UntilStatement({required this.condition, required this.body});

  final Program condition;
  final Program body;
}

final class ForStatement extends Statement {
  const ForStatement({
    required this.variableName,
    required this.items,
    required this.usePositionalParameters,
    required this.body,
  });

  final String variableName;
  final List<Word> items;
  final bool usePositionalParameters;
  final Program body;
}

final class ArithmeticForStatement extends Statement {
  const ArithmeticForStatement({
    required this.initializerSource,
    required this.conditionSource,
    required this.updateSource,
    required this.body,
  });

  final String initializerSource;
  final String conditionSource;
  final String updateSource;
  final Program body;
}

final class SelectStatement extends Statement {
  const SelectStatement({
    required this.variableName,
    required this.items,
    required this.usePositionalParameters,
    required this.body,
  });

  final String variableName;
  final List<Word> items;
  final bool usePositionalParameters;
  final Program body;
}

final class CoprocessStatement extends Statement {
  const CoprocessStatement({
    required this.name,
    required this.statement,
    this.source = '',
  });

  final String? name;
  final Statement statement;
  final String source;
}

final class CaseStatement extends Statement {
  const CaseStatement({required this.subject, required this.clauses});

  final Word subject;
  final List<CaseClause> clauses;
}

enum CaseClauseTerminator { stop, fallthroughBody, fallthroughPattern }

final class CaseClause {
  const CaseClause({
    required this.patterns,
    required this.body,
    this.terminator = CaseClauseTerminator.stop,
  });

  final List<Word> patterns;
  final Program body;
  final CaseClauseTerminator terminator;
}

final class Pipeline {
  const Pipeline(this.stages);

  final List<PipelineStage> stages;
}

sealed class PipelineStage {
  const PipelineStage();
}

final class CommandPipelineStage extends PipelineStage {
  const CommandPipelineStage(this.command);

  final SimpleCommand command;
}

final class StatementPipelineStage extends PipelineStage {
  const StatementPipelineStage(this.statement);

  final Statement statement;
}

final class SimpleCommand {
  const SimpleCommand(this.items);

  final List<CommandItem> items;

  Iterable<Assignment> get assignments => items.whereType<Assignment>();

  List<Word> get arguments => items
      .whereType<Argument>()
      .map((Argument argument) => argument.word)
      .toList(growable: false);

  Iterable<Redirection> get redirections => items.whereType<Redirection>();

  bool get hasCommand => items.any((CommandItem item) => item is Argument);
}

sealed class CommandItem {
  const CommandItem();
}

final class Assignment extends CommandItem {
  const Assignment.scalar({
    required this.name,
    required this.value,
    this.subscript,
    this.append = false,
  }) : arrayLiteral = null;

  const Assignment.arrayLiteral({
    required this.name,
    required this.arrayLiteral,
    this.append = false,
  }) : value = null,
       subscript = null;

  final String name;
  final Word? subscript;
  final bool append;
  final Word? value;
  final ArrayLiteral? arrayLiteral;

  bool get isArrayLiteral => arrayLiteral != null;
}

final class ArrayLiteral {
  const ArrayLiteral(this.elements);

  final List<Word> elements;
}

final class Argument extends CommandItem {
  const Argument(this.word);

  final Word word;
}

enum RedirectionType {
  input,
  output,
  clobberOutput,
  append,
  readWrite,
  duplicateInput,
  duplicateOutput,
  outputAndError,
  appendOutputAndError,
  hereDocument,
  hereString,
}

final class Redirection extends CommandItem {
  const Redirection({
    required this.type,
    this.fileDescriptor,
    this.allocatedFileDescriptorName,
    this.target,
    this.hereDocumentBody,
    this.expandHereDocument = false,
  });

  final RedirectionType type;
  final int? fileDescriptor;
  final String? allocatedFileDescriptorName;
  final Word? target;
  final String? hereDocumentBody;
  final bool expandHereDocument;
}

final class Word {
  const Word(this.parts);

  final List<WordPart> parts;

  bool get isStatic => parts.every((WordPart part) => part is LiteralPart);

  String get staticText {
    if (!isStatic) {
      throw StateError('Word contains variable expansions.');
    }

    return parts
        .cast<LiteralPart>()
        .map((LiteralPart part) => part.text)
        .join();
  }
}

sealed class WordPart {
  const WordPart();
}

enum ProcessSubstitutionKind { input, output }

final class LiteralPart extends WordPart {
  const LiteralPart(this.text, {this.quoted = false});

  final String text;
  final bool quoted;
}

final class VariablePart extends WordPart {
  const VariablePart(this.name, {this.quoted = false});

  final String name;
  final bool quoted;
}

final class ParameterExpansionPart extends WordPart {
  const ParameterExpansionPart(this.body, {this.quoted = false});

  final String body;
  final bool quoted;
}

final class CommandSubstitutionPart extends WordPart {
  const CommandSubstitutionPart(this.source, {this.quoted = false});

  final String source;
  final bool quoted;
}

final class ArithmeticExpansionPart extends WordPart {
  const ArithmeticExpansionPart(this.source, {this.quoted = false});

  final String source;
  final bool quoted;
}

final class LocaleTranslationPart extends WordPart {
  const LocaleTranslationPart(this.source);

  final String source;
}

final class ProcessSubstitutionPart extends WordPart {
  const ProcessSubstitutionPart(this.source, {required this.kind});

  final String source;
  final ProcessSubstitutionKind kind;
}
