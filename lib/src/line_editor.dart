final class DashLineEditor {
  DashLineEditor({List<String> history = const <String>[]})
    : _history = List<String>.from(history);

  final List<String> _history;
  String _buffer = '';
  int _cursor = 0;
  int? _historyIndex;
  String _historyDraft = '';
  String _killBuffer = '';

  String get buffer => _buffer;
  int get cursor => _cursor;
  bool get isEmpty => _buffer.isEmpty;

  void insertText(String text) {
    if (text.isEmpty) {
      return;
    }

    _buffer =
        '${_buffer.substring(0, _cursor)}$text${_buffer.substring(_cursor)}';
    _cursor += text.length;
    _resetHistoryNavigation();
  }

  void deleteBackward() {
    if (_cursor == 0) {
      return;
    }

    _buffer =
        '${_buffer.substring(0, _cursor - 1)}${_buffer.substring(_cursor)}';
    _cursor -= 1;
    _resetHistoryNavigation();
  }

  void deleteForward() {
    if (_cursor >= _buffer.length) {
      return;
    }

    _buffer =
        '${_buffer.substring(0, _cursor)}${_buffer.substring(_cursor + 1)}';
    _resetHistoryNavigation();
  }

  void deleteToStart() {
    if (_cursor == 0) {
      return;
    }
    _rememberKill(_buffer.substring(0, _cursor));
    _buffer = _buffer.substring(_cursor);
    _cursor = 0;
    _resetHistoryNavigation();
  }

  void deleteToEnd() {
    if (_cursor >= _buffer.length) {
      return;
    }
    _rememberKill(_buffer.substring(_cursor));
    _buffer = _buffer.substring(0, _cursor);
    _resetHistoryNavigation();
  }

  void deleteWordBackward() {
    if (_cursor == 0) {
      return;
    }

    int start = _cursor;
    while (start > 0 && _buffer[start - 1].trim().isEmpty) {
      start -= 1;
    }
    while (start > 0 && _buffer[start - 1].trim().isNotEmpty) {
      start -= 1;
    }
    _rememberKill(_buffer.substring(start, _cursor));
    _buffer = '${_buffer.substring(0, start)}${_buffer.substring(_cursor)}';
    _cursor = start;
    _resetHistoryNavigation();
  }

  void deleteWordForward() {
    if (_cursor >= _buffer.length) {
      return;
    }

    int end = _cursor;
    while (end < _buffer.length && _buffer[end].trim().isEmpty) {
      end += 1;
    }
    while (end < _buffer.length && _buffer[end].trim().isNotEmpty) {
      end += 1;
    }
    _rememberKill(_buffer.substring(_cursor, end));
    _buffer = '${_buffer.substring(0, _cursor)}${_buffer.substring(end)}';
    _resetHistoryNavigation();
  }

  void yank() {
    if (_killBuffer.isEmpty) {
      return;
    }
    insertText(_killBuffer);
  }

  void transposeCharacters() {
    if (_buffer.length < 2) {
      return;
    }

    if (_cursor == 0) {
      _cursor = 1;
    }
    if (_cursor >= _buffer.length) {
      _cursor = _buffer.length - 1;
    }

    final int left = _cursor - 1;
    final int right = _cursor;
    final List<String> characters = _buffer.split('');
    final String swap = characters[left];
    characters[left] = characters[right];
    characters[right] = swap;
    _buffer = characters.join();
    if (_cursor < _buffer.length) {
      _cursor += 1;
    }
    _resetHistoryNavigation();
  }

  void moveLeft() {
    if (_cursor > 0) {
      _cursor -= 1;
    }
  }

  void moveRight() {
    if (_cursor < _buffer.length) {
      _cursor += 1;
    }
  }

  void moveToStart() {
    _cursor = 0;
  }

  void moveToEnd() {
    _cursor = _buffer.length;
  }

  void moveWordLeft() {
    if (_cursor == 0) {
      return;
    }
    while (_cursor > 0 && _buffer[_cursor - 1].trim().isEmpty) {
      _cursor -= 1;
    }
    while (_cursor > 0 && _buffer[_cursor - 1].trim().isNotEmpty) {
      _cursor -= 1;
    }
  }

  void moveWordRight() {
    if (_cursor >= _buffer.length) {
      return;
    }
    while (_cursor < _buffer.length && _buffer[_cursor].trim().isEmpty) {
      _cursor += 1;
    }
    while (_cursor < _buffer.length && _buffer[_cursor].trim().isNotEmpty) {
      _cursor += 1;
    }
  }

  void previousHistory() {
    if (_history.isEmpty) {
      return;
    }

    if (_historyIndex == null) {
      _historyDraft = _buffer;
      _historyIndex = _history.length - 1;
    } else if (_historyIndex! > 0) {
      _historyIndex = _historyIndex! - 1;
    }

    _loadHistoryEntry();
  }

  void nextHistory() {
    if (_historyIndex == null) {
      return;
    }

    if (_historyIndex! < _history.length - 1) {
      _historyIndex = _historyIndex! + 1;
      _loadHistoryEntry();
      return;
    }

    _historyIndex = null;
    _buffer = _historyDraft;
    _cursor = _buffer.length;
  }

  String takeLine() {
    final String line = _buffer;
    _buffer = '';
    _cursor = 0;
    _historyIndex = null;
    _historyDraft = '';
    return line;
  }

  void _rememberKill(String text) {
    if (text.isNotEmpty) {
      _killBuffer = text;
    }
  }

  void _loadHistoryEntry() {
    if (_historyIndex == null) {
      return;
    }

    _buffer = _history[_historyIndex!];
    _cursor = _buffer.length;
  }

  void _resetHistoryNavigation() {
    if (_historyIndex == null) {
      return;
    }

    _historyIndex = null;
    _historyDraft = _buffer;
  }
}
