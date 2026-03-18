import 'dart:io';

const Set<String> dashTrapEventNames = <String>{
  'DEBUG',
  'EXIT',
  'ERR',
  'RETURN',
};

final List<_DashTrapSignalEntry> _dashTrapSignalEntries =
    _buildDashTrapSignalEntries();

final Map<String, ProcessSignal> _dashTrapSignals =
    Map<String, ProcessSignal>.unmodifiable(<String, ProcessSignal>{
      for (final _DashTrapSignalEntry entry in _dashTrapSignalEntries)
        entry.name: entry.signal,
    });

final Map<int, String> _dashTrapSignalNumbers =
    Map<int, String>.unmodifiable(<int, String>{
      for (final _DashTrapSignalEntry entry in _dashTrapSignalEntries)
        entry.signal.signalNumber: entry.name,
    });

String? normalizeDashTrapName(String name) {
  final String trimmed = name.trim();
  if (trimmed.isEmpty) {
    return null;
  }

  if (trimmed == '0') {
    return 'EXIT';
  }

  final int? signalNumber = int.tryParse(trimmed);
  if (signalNumber != null) {
    return _dashTrapSignalNumbers[signalNumber];
  }

  String upper = trimmed.toUpperCase();
  if (upper.startsWith('SIG')) {
    upper = upper.substring(3);
  }

  if (dashTrapEventNames.contains(upper)) {
    return upper;
  }

  return _dashTrapSignals.containsKey(upper) ? upper : null;
}

ProcessSignal? dashTrapSignal(String name) => _dashTrapSignals[name];

List<MapEntry<int, String>> dashTrapSignalEntries() {
  final List<MapEntry<int, String>> entries = _dashTrapSignalNumbers.entries
      .toList(growable: false);
  entries.sort((MapEntry<int, String> left, MapEntry<int, String> right) {
    return left.key.compareTo(right.key);
  });
  return entries;
}

List<_DashTrapSignalEntry> _buildDashTrapSignalEntries() {
  const List<_DashTrapSignalEntry> candidates = <_DashTrapSignalEntry>[
    _DashTrapSignalEntry('HUP', ProcessSignal.sighup),
    _DashTrapSignalEntry('INT', ProcessSignal.sigint),
    _DashTrapSignalEntry('QUIT', ProcessSignal.sigquit),
    _DashTrapSignalEntry('PIPE', ProcessSignal.sigpipe),
    _DashTrapSignalEntry('ALRM', ProcessSignal.sigalrm),
    _DashTrapSignalEntry('TERM', ProcessSignal.sigterm),
    _DashTrapSignalEntry('CHLD', ProcessSignal.sigchld),
    _DashTrapSignalEntry('CONT', ProcessSignal.sigcont),
    _DashTrapSignalEntry('TSTP', ProcessSignal.sigtstp),
    _DashTrapSignalEntry('TTIN', ProcessSignal.sigttin),
    _DashTrapSignalEntry('TTOU', ProcessSignal.sigttou),
    _DashTrapSignalEntry('USR1', ProcessSignal.sigusr1),
    _DashTrapSignalEntry('USR2', ProcessSignal.sigusr2),
    _DashTrapSignalEntry('WINCH', ProcessSignal.sigwinch),
  ];

  final List<_DashTrapSignalEntry> entries = <_DashTrapSignalEntry>[];
  final Set<int> seenNumbers = <int>{};
  for (final _DashTrapSignalEntry entry in candidates) {
    final int signalNumber = entry.signal.signalNumber;
    if (signalNumber <= 0 || !seenNumbers.add(signalNumber)) {
      continue;
    }
    entries.add(entry);
  }
  return entries;
}

final class _DashTrapSignalEntry {
  const _DashTrapSignalEntry(this.name, this.signal);

  final String name;
  final ProcessSignal signal;
}
