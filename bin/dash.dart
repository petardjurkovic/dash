import 'dart:io' as io;

import 'package:dash/dash.dart';

Future<void> main(List<String> args) async {
  final DashShell shell = DashShell();

  try {
    final int result = await _run(shell, args);
    if (result != 0) {
      io.exitCode = result;
    }
  } on DashSyntaxException catch (error) {
    io.stderr.writeln(error);
    io.exitCode = 2;
  } on DashRuntimeException catch (error) {
    io.stderr.writeln(error);
    io.exitCode = 1;
  } finally {
    await shell.close();
  }
}

Future<int> _run(DashShell shell, List<String> args) async {
  if (args.isEmpty) {
    return _runRepl(shell);
  }

  if (args.length >= 2 && args.first == '-c') {
    final DashExecutionResult result = await shell.execute(
      args[1],
      stdout: io.stdout,
      stderr: io.stderr,
      arg0: args.length >= 3 ? args[2] : 'dash',
      positionalParameters: args.length >= 4
          ? args.sublist(3)
          : const <String>[],
    );
    return result.exitCode;
  }

  if (args.first == '-c') {
    io.stderr.writeln('Usage: dash -c <command>');
    return 64;
  }

  final io.File script = io.File(args.first);
  if (!script.existsSync()) {
    io.stderr.writeln('dash: script not found: ${args.first}');
    return 66;
  }

  final DashExecutionResult result = await shell.execute(
    await script.readAsString(),
    stdout: io.stdout,
    stderr: io.stderr,
    arg0: args.first,
    positionalParameters: args.length > 1 ? args.sublist(1) : const <String>[],
  );
  return result.exitCode;
}

Future<int> _runRepl(DashShell shell) async {
  final StringBuffer pendingSource = StringBuffer();

  while (true) {
    final String? line = _readInteractiveLine(
      shell,
      continuation: pendingSource.isNotEmpty,
    );
    if (line == null) {
      if (shell.handleInteractiveEof(stderr: io.stderr)) {
        io.stdout.writeln();
        return 0;
      }
      continue;
    }

    if (pendingSource.isEmpty && line.trim().isEmpty) {
      continue;
    }

    if (pendingSource.isNotEmpty) {
      pendingSource.writeln(line);
    } else {
      pendingSource.write(line);
    }

    final String source = pendingSource.toString();
    if (!shell.isInteractiveInputComplete(source)) {
      continue;
    }

    try {
      final DashExecutionResult result = await shell.execute(
        source,
        stdout: io.stdout,
        stderr: io.stderr,
        interactive: true,
      );
      pendingSource.clear();
      if (result.shouldExit) {
        return result.exitCode;
      }
    } on DashSyntaxException catch (error) {
      pendingSource.clear();
      io.stderr.writeln(error);
    } on DashRuntimeException catch (error) {
      pendingSource.clear();
      io.stderr.writeln(error);
    }
  }
}

String? _readInteractiveLine(DashShell shell, {bool continuation = false}) {
  final String prompt = shell.prompt(continuation: continuation);
  if (!io.stdin.hasTerminal || !io.stdout.hasTerminal) {
    io.stdout.write(prompt);
    return io.stdin.readLineSync();
  }

  final DashLineEditor editor = DashLineEditor(
    history: shell.historySnapshot(),
  );
  final bool previousLineMode = io.stdin.lineMode;
  final bool previousEchoMode = io.stdin.echoMode;

  io.stdout.write(prompt);
  io.stdin.lineMode = false;
  io.stdin.echoMode = false;

  try {
    while (true) {
      final int byte = io.stdin.readByteSync();
      switch (byte) {
        case 1:
          editor.moveToStart();
          _renderEditedLine(prompt, editor);
          break;
        case 2:
          editor.moveLeft();
          _renderEditedLine(prompt, editor);
          break;
        case 4:
          if (editor.isEmpty) {
            return null;
          }
          editor.deleteForward();
          _renderEditedLine(prompt, editor);
          break;
        case 5:
          editor.moveToEnd();
          _renderEditedLine(prompt, editor);
          break;
        case 6:
          editor.moveRight();
          _renderEditedLine(prompt, editor);
          break;
        case 8:
        case 127:
          editor.deleteBackward();
          _renderEditedLine(prompt, editor);
          break;
        case 11:
          editor.deleteToEnd();
          _renderEditedLine(prompt, editor);
          break;
        case 12:
          io.stdout.write('\x1b[2J\x1b[H');
          _renderEditedLine(prompt, editor);
          break;
        case 10:
        case 13:
          io.stdout.writeln();
          return editor.takeLine();
        case 20:
          editor.transposeCharacters();
          _renderEditedLine(prompt, editor);
          break;
        case 21:
          editor.deleteToStart();
          _renderEditedLine(prompt, editor);
          break;
        case 23:
          editor.deleteWordBackward();
          _renderEditedLine(prompt, editor);
          break;
        case 25:
          editor.yank();
          _renderEditedLine(prompt, editor);
          break;
        case 14:
          editor.nextHistory();
          _renderEditedLine(prompt, editor);
          break;
        case 16:
          editor.previousHistory();
          _renderEditedLine(prompt, editor);
          break;
        case 27:
          _handleEscapeSequence(editor);
          _renderEditedLine(prompt, editor);
          break;
        default:
          if (byte >= 32 && byte <= 126) {
            editor.insertText(String.fromCharCode(byte));
            _renderEditedLine(prompt, editor);
          }
          break;
      }
    }
  } finally {
    io.stdin.lineMode = previousLineMode;
    io.stdin.echoMode = previousEchoMode;
  }
}

void _handleEscapeSequence(DashLineEditor editor) {
  final int next = io.stdin.readByteSync();
  if (next == 79) {
    final int code = io.stdin.readByteSync();
    switch (code) {
      case 70:
        editor.moveToEnd();
        break;
      case 72:
        editor.moveToStart();
        break;
      default:
        break;
    }
    return;
  }

  if (next != 91) {
    switch (next) {
      case 98:
      case 66:
        editor.moveWordLeft();
        break;
      case 100:
      case 68:
        editor.deleteWordForward();
        break;
      case 102:
      case 70:
        editor.moveWordRight();
        break;
      default:
        break;
    }
    return;
  }

  final int code = io.stdin.readByteSync();
  switch (code) {
    case 65:
      editor.previousHistory();
      break;
    case 66:
      editor.nextHistory();
      break;
    case 67:
      editor.moveRight();
      break;
    case 68:
      editor.moveLeft();
      break;
    case 70:
      editor.moveToEnd();
      break;
    case 72:
      editor.moveToStart();
      break;
    case 49:
      if (io.stdin.readByteSync() == 126) {
        editor.moveToStart();
      }
      break;
    case 51:
      if (io.stdin.readByteSync() == 126) {
        editor.deleteForward();
      }
      break;
    case 52:
      if (io.stdin.readByteSync() == 126) {
        editor.moveToEnd();
      }
      break;
    case 53:
      if (io.stdin.readByteSync() == 126) {
        editor.moveToStart();
      }
      break;
    case 54:
      if (io.stdin.readByteSync() == 126) {
        editor.moveToEnd();
      }
      break;
    default:
      break;
  }
}

void _renderEditedLine(String prompt, DashLineEditor editor) {
  io.stdout.write('\r\x1b[2K$prompt${editor.buffer}');
  final int targetColumn = prompt.length + editor.cursor;
  final int lineLength = prompt.length + editor.buffer.length;
  if (lineLength > targetColumn) {
    io.stdout.write('\r');
    if (targetColumn > 0) {
      io.stdout.write('\x1b[${targetColumn}C');
    }
  }
}
