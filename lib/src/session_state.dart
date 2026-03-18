import 'dart:collection';

final class DashSessionState {
  DashSessionState({
    List<String>? historyEntries,
    Set<String>? disabledBuiltins,
    Duration? shellUserTime,
    Duration? shellSystemTime,
    Duration? childUserTime,
    Duration? childSystemTime,
    Map<String, int>? historyWriteCounts,
    Map<String, int>? historyReadCounts,
  }) : _historyEntries = List<String>.from(historyEntries ?? const <String>[]),
       _disabledBuiltins = <String>{...disabledBuiltins ?? const <String>{}},
       _shellUserTime = shellUserTime ?? Duration.zero,
       _shellSystemTime = shellSystemTime ?? Duration.zero,
       _childUserTime = childUserTime ?? Duration.zero,
       _childSystemTime = childSystemTime ?? Duration.zero,
       _historyWriteCounts =
           <String, int>{...historyWriteCounts ?? const <String, int>{}},
       _historyReadCounts =
           <String, int>{...historyReadCounts ?? const <String, int>{}};

  final List<String> _historyEntries;
  final Set<String> _disabledBuiltins;
  final Map<String, int> _historyWriteCounts;
  final Map<String, int> _historyReadCounts;
  Duration _shellUserTime;
  Duration _shellSystemTime;
  Duration _childUserTime;
  Duration _childSystemTime;

  DashSessionState fork() {
    return DashSessionState(
      historyEntries: _historyEntries,
      disabledBuiltins: _disabledBuiltins,
      shellUserTime: _shellUserTime,
      shellSystemTime: _shellSystemTime,
      childUserTime: _childUserTime,
      childSystemTime: _childSystemTime,
      historyWriteCounts: _historyWriteCounts,
      historyReadCounts: _historyReadCounts,
    );
  }

  List<String> historySnapshot() => List<String>.unmodifiable(_historyEntries);

  int get historyLength => _historyEntries.length;

  String? historyEntryAt(int oneBasedIndex) {
    if (oneBasedIndex < 1 || oneBasedIndex > _historyEntries.length) {
      return null;
    }
    return _historyEntries[oneBasedIndex - 1];
  }

  ListQueue<String> recentHistory([int? count]) {
    final Iterable<String> entries = count == null || count >= _historyEntries.length
        ? _historyEntries
        : _historyEntries.skip(_historyEntries.length - count);
    return ListQueue<String>.from(entries);
  }

  void addHistoryEntry(String entry) {
    _historyEntries.add(entry);
  }

  void addHistoryEntries(Iterable<String> entries) {
    _historyEntries.addAll(entries);
  }

  void clearHistory() {
    _historyEntries.clear();
    _historyWriteCounts.clear();
    _historyReadCounts.clear();
  }

  bool deleteHistoryEntry(int oneBasedIndex) {
    if (oneBasedIndex < 1 || oneBasedIndex > _historyEntries.length) {
      return false;
    }
    _historyEntries.removeAt(oneBasedIndex - 1);
    for (final String path in _historyWriteCounts.keys.toList(growable: false)) {
      final int current = _historyWriteCounts[path] ?? 0;
      if (current < 0) {
        _historyWriteCounts[path] = 0;
      } else if (current > _historyEntries.length) {
        _historyWriteCounts[path] = _historyEntries.length;
      } else {
        _historyWriteCounts[path] = current;
      }
    }
    return true;
  }

  bool builtinEnabled(String name) => !_disabledBuiltins.contains(name);

  void setBuiltinEnabled(String name, bool enabled) {
    if (enabled) {
      _disabledBuiltins.remove(name);
    } else {
      _disabledBuiltins.add(name);
    }
  }

  Set<String> disabledBuiltinsSnapshot() =>
      Set<String>.unmodifiable(_disabledBuiltins);

  Duration get shellUserTime => _shellUserTime;
  Duration get shellSystemTime => _shellSystemTime;
  Duration get childUserTime => _childUserTime;
  Duration get childSystemTime => _childSystemTime;

  void addShellTime({Duration user = Duration.zero, Duration system = Duration.zero}) {
    _shellUserTime += user;
    _shellSystemTime += system;
  }

  void addChildTime({Duration user = Duration.zero, Duration system = Duration.zero}) {
    _childUserTime += user;
    _childSystemTime += system;
  }

  List<String> historyEntriesForWrite(String path) {
    _historyWriteCounts[path] = _historyEntries.length;
    return List<String>.from(_historyEntries);
  }

  List<String> historyEntriesForAppend(String path) {
    final int start = _historyWriteCounts[path] ?? 0;
    final List<String> entries = List<String>.from(_historyEntries.skip(start));
    _historyWriteCounts[path] = _historyEntries.length;
    return entries;
  }

  List<String> historyEntriesForRead(String path, List<String> fileEntries) {
    _historyReadCounts[path] = fileEntries.length;
    return List<String>.from(fileEntries);
  }

  List<String> unreadHistoryEntriesForRead(String path, List<String> fileEntries) {
    final int start = (_historyReadCounts[path] ?? 0).clamp(0, fileEntries.length);
    _historyReadCounts[path] = fileEntries.length;
    return List<String>.from(fileEntries.skip(start));
  }
}
