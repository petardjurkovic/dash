import 'dart:io';

import 'ast.dart';
import 'error.dart';
import 'parser.dart';

enum DashFileDescriptorResourceKind { stdoutStream, stderrStream, file }

final class DashFileDescriptorResource {
  DashFileDescriptorResource.stdoutStream()
    : kind = DashFileDescriptorResourceKind.stdoutStream,
      path = null,
      displayTarget = null,
      readable = false,
      writable = true,
      appendWrites = false,
      _position = 0;

  DashFileDescriptorResource.stderrStream()
    : kind = DashFileDescriptorResourceKind.stderrStream,
      path = null,
      displayTarget = null,
      readable = false,
      writable = true,
      appendWrites = false,
      _position = 0;

  DashFileDescriptorResource.file({
    required this.path,
    required this.displayTarget,
    required this.readable,
    required this.writable,
    this.appendWrites = false,
    int position = 0,
  }) : kind = DashFileDescriptorResourceKind.file,
       _position = position;

  final DashFileDescriptorResourceKind kind;
  final String? path;
  final String? displayTarget;
  final bool readable;
  final bool writable;
  final bool appendWrites;
  int _position;

  int get position => _position;

  set position(int value) {
    _position = value;
  }
}

final class DashEnvironment {
  DashEnvironment({
    Map<String, String>? variables,
    Set<String>? exportedVariables,
    Set<String>? exportedFunctions,
    Map<String, Map<String, String>>? indexedArrays,
    Set<String>? associativeArrays,
    Map<String, String>? namerefs,
    Map<String, bool>? shellOptions,
    Map<String, bool>? shoptOptions,
    Map<String, String>? traps,
    Directory? workingDirectory,
    Map<String, FunctionDefinition>? functions,
    List<String>? positionalParameters,
    Map<int, DashFileDescriptorResource>? allocatedFileDescriptors,
    Map<String, String>? aliases,
    List<String>? directoryStack,
    Map<String, String>? commandHashes,
    int? umaskValue,
    Map<String, int?>? softUlimits,
    Map<String, int?>? hardUlimits,
  }) : _variables = _initialVariables(variables),
       _exportedVariables = exportedVariables != null
           ? <String>{...exportedVariables}
           : <String>{
               for (final String name in <String>{
                 ..._mergedEnvironment(variables).keys,
               })
                 if (_isValidProcessEnvironmentName(name)) name,
             },
       _exportedFunctions = exportedFunctions != null
           ? <String>{...exportedFunctions}
           : _importedFunctionDefinitions(variables).keys.toSet(),
       _indexedArrays = indexedArrays != null
           ? <String, Map<String, String>>{
               for (final MapEntry<String, Map<String, String>> entry
                   in indexedArrays.entries)
                 entry.key: <String, String>{...entry.value},
             }
           : <String, Map<String, String>>{},
       _associativeArrays = associativeArrays != null
           ? <String>{...associativeArrays}
           : <String>{},
       _namerefs = namerefs != null
           ? <String, String>{...namerefs}
           : <String, String>{},
       _functions = functions != null
           ? <String, FunctionDefinition>{...functions}
           : _importedFunctionDefinitions(variables),
       _positionalParameters = <String>[...?positionalParameters],
       _allocatedFileDescriptors = allocatedFileDescriptors != null
           ? <int, DashFileDescriptorResource>{...allocatedFileDescriptors}
           : <int, DashFileDescriptorResource>{},
       _aliases = aliases != null
           ? <String, String>{...aliases}
           : <String, String>{},
       _directoryStack = <String>[...?directoryStack],
       _commandHashes = commandHashes != null
           ? <String, String>{...commandHashes}
           : <String, String>{},
       _umaskValue = umaskValue ?? _defaultUmaskValue,
       _softUlimits = softUlimits != null
           ? <String, int?>{...softUlimits}
           : <String, int?>{..._defaultSoftUlimits},
       _hardUlimits = hardUlimits != null
           ? <String, int?>{...hardUlimits}
           : <String, int?>{..._defaultHardUlimits},
       _traps = traps != null ? <String, String>{...traps} : <String, String>{},
       _shellOptions = <String, bool>{
         ..._defaultShellOptions,
         ...?shellOptions,
       },
       _shoptOptions = <String, bool>{
         ..._defaultShoptOptions,
         ...?shoptOptions,
       },
       _workingDirectory = Directory(
         (workingDirectory ?? Directory.current).absolute.path,
       ) {
    _syncWorkingDirectoryVariables(oldPath: null);
  }

  final Map<String, String> _variables;
  final Set<String> _exportedVariables;
  final Set<String> _exportedFunctions;
  final Map<String, Map<String, String>> _indexedArrays;
  final Set<String> _associativeArrays;
  final Map<String, String> _namerefs;
  final Map<String, FunctionDefinition> _functions;
  List<String> _positionalParameters;
  final Map<int, DashFileDescriptorResource> _allocatedFileDescriptors;
  final Map<String, String> _aliases;
  final List<String> _directoryStack;
  final Map<String, String> _commandHashes;
  int _umaskValue;
  final Map<String, int?> _softUlimits;
  final Map<String, int?> _hardUlimits;
  final Map<String, String> _traps;
  final Map<String, bool> _shellOptions;
  final Map<String, bool> _shoptOptions;
  Directory _workingDirectory;
  final List<Map<String, _ScopedVariableState>> _localFrames =
      <Map<String, _ScopedVariableState>>[];
  final List<void Function()> _trapListeners = <void Function()>[];

  Directory get workingDirectory => _workingDirectory;
  bool get hasLocalScope => _localFrames.isNotEmpty;
  String? get argv0 => _variables['0'];
  bool containsVariable(String name) {
    if (_variables.containsKey(name) ||
        _indexedArrays.containsKey(name) ||
        _namerefs.containsKey(name)) {
      return true;
    }

    final String resolvedName = _resolveNamerefTarget(name);
    final _ArrayReference? arrayReference = _parseArrayReference(resolvedName);
    if (arrayReference != null) {
      return _indexedArrays[arrayReference.name]?.containsKey(
            arrayReference.subscript,
          ) ??
          false;
    }

    return false;
  }

  bool hasFunction(String name) => _functions.containsKey(name);

  String? operator [](String name) {
    if (name == '#') {
      return '${_positionalParameters.length}';
    }

    if (name == '@' || name == '*') {
      return _positionalParameters.join(' ');
    }

    final int? index = int.tryParse(name);
    if (index != null) {
      if (index == 0) {
        return _variables['0'];
      }

      return index <= _positionalParameters.length
          ? _positionalParameters[index - 1]
          : '';
    }

    final String resolvedName = _resolveNamerefTarget(name);
    final _ArrayReference? arrayReference = _parseArrayReference(resolvedName);
    if (arrayReference != null) {
      return arrayElement(arrayReference.name, arrayReference.subscript);
    }

    if (_variables.containsKey(resolvedName)) {
      return _variables[resolvedName];
    }

    return arrayElement(resolvedName, '0');
  }

  Map<String, String> snapshot() =>
      Map<String, String>.unmodifiable(_variables);

  Set<String> exportedVariablesSnapshot() =>
      Set<String>.unmodifiable(_exportedVariables);

  Set<String> exportedFunctionsSnapshot() =>
      Set<String>.unmodifiable(_exportedFunctions);

  Map<String, Map<String, String>> indexedArraysSnapshot() =>
      <String, Map<String, String>>{
        for (final MapEntry<String, Map<String, String>> entry
            in _indexedArrays.entries)
          entry.key: Map<String, String>.unmodifiable(entry.value),
      };

  Set<String> associativeArraysSnapshot() =>
      Set<String>.unmodifiable(_associativeArrays);

  Map<String, String> namerefsSnapshot() =>
      Map<String, String>.unmodifiable(_namerefs);

  Map<String, bool> shellOptionsSnapshot() =>
      Map<String, bool>.unmodifiable(_shellOptions);

  Map<String, bool> shoptOptionsSnapshot() =>
      Map<String, bool>.unmodifiable(_shoptOptions);

  Map<String, FunctionDefinition> snapshotFunctions() =>
      Map<String, FunctionDefinition>.unmodifiable(_functions);

  List<String> positionalParametersSnapshot() =>
      List<String>.unmodifiable(_positionalParameters);

  Map<int, DashFileDescriptorResource> allocatedFileDescriptorsSnapshot() =>
      Map<int, DashFileDescriptorResource>.unmodifiable(
        _allocatedFileDescriptors,
      );

  Map<String, String> aliasesSnapshot() =>
      Map<String, String>.unmodifiable(_aliases);

  List<String> directoryStackSnapshot() =>
      List<String>.unmodifiable(_directoryStack);

  Map<String, String> commandHashesSnapshot() =>
      Map<String, String>.unmodifiable(_commandHashes);

  int get umaskValue => _umaskValue;

  Map<String, int?> softUlimitsSnapshot() =>
      Map<String, int?>.unmodifiable(_softUlimits);

  Map<String, int?> hardUlimitsSnapshot() =>
      Map<String, int?>.unmodifiable(_hardUlimits);

  Map<String, String> trapsSnapshot() =>
      Map<String, String>.unmodifiable(_traps);

  String? aliasValue(String name) => _aliases[name];

  void setAlias(String name, String value) {
    _aliases[name] = value;
  }

  void removeAlias(String name) {
    _aliases.remove(name);
  }

  void clearAliases() {
    _aliases.clear();
  }

  void clearDirectoryStack() {
    _directoryStack.clear();
  }

  void pushDirectoryStackEntry(String path) {
    _directoryStack.insert(0, path);
  }

  String? popDirectoryStackEntry() {
    if (_directoryStack.isEmpty) {
      return null;
    }
    return _directoryStack.removeAt(0);
  }

  String? rotateDirectoryStack() {
    if (_directoryStack.isEmpty) {
      return null;
    }
    final String next = _directoryStack.removeAt(0);
    _directoryStack.insert(0, workingDirectory.path);
    return next;
  }

  String? commandHash(String name) => _commandHashes[name];

  void setCommandHash(String name, String path) {
    _commandHashes[name] = path;
  }

  void removeCommandHash(String name) {
    _commandHashes.remove(name);
  }

  void clearCommandHashes() {
    _commandHashes.clear();
  }

  void setUmaskValue(int value) {
    _umaskValue = value & 0x1FF;
  }

  int? ulimit(String resource, {bool hard = false}) =>
      (hard ? _hardUlimits : _softUlimits)[resource];

  void setUlimit(
    String resource,
    int? value, {
    bool hard = false,
    bool soft = false,
  }) {
    if (!hard && !soft) {
      _softUlimits[resource] = value;
      _hardUlimits[resource] = value;
      return;
    }
    if (soft) {
      _softUlimits[resource] = value;
    }
    if (hard) {
      _hardUlimits[resource] = value;
    }
  }

  void setVariable(String name, String value, {bool? exported}) {
    final String resolvedName = _resolveNamerefTarget(name);
    final _ArrayReference? arrayReference = _parseArrayReference(resolvedName);
    if (arrayReference != null) {
      setArrayElement(
        arrayReference.name,
        arrayReference.subscript,
        value,
        associative: int.tryParse(arrayReference.subscript) == null,
      );
      return;
    }

    _indexedArrays.remove(resolvedName);
    _associativeArrays.remove(resolvedName);
    _namerefs.remove(resolvedName);
    name = resolvedName;
    _variables[name] = value;
    if (exported == true) {
      _exportedVariables.add(name);
    } else if (exported == false) {
      _exportedVariables.remove(name);
    } else if (shellOptionEnabled('allexport') &&
        _isProcessEnvironmentName(name)) {
      _exportedVariables.add(name);
    }
  }

  void unsetVariable(String name) {
    final String resolvedName = _resolveNamerefTarget(name);
    final _ArrayReference? arrayReference = _parseArrayReference(resolvedName);
    if (arrayReference != null) {
      unsetArrayElement(arrayReference.name, arrayReference.subscript);
      return;
    }

    _variables.remove(resolvedName);
    _indexedArrays.remove(resolvedName);
    _associativeArrays.remove(resolvedName);
    _namerefs.remove(resolvedName);
    _exportedVariables.remove(resolvedName);
  }

  void restoreVariables(Map<String, String> variables) {
    _variables
      ..clear()
      ..addAll(variables);
  }

  void setPositionalParameters(Iterable<String> parameters) {
    _positionalParameters = List<String>.from(parameters);
  }

  bool shiftPositionalParameters([int count = 1]) {
    if (count < 0 || count > _positionalParameters.length) {
      return false;
    }

    _positionalParameters.removeRange(0, count);
    return true;
  }

  void setLastExitCode(int exitCode) {
    _variables['?'] = '$exitCode';
  }

  void setArgv0(String value) {
    _variables['0'] = value;
  }

  void markExported(String name) {
    _exportedVariables.add(name);
  }

  void unmarkExported(String name) {
    _exportedVariables.remove(name);
  }

  bool isExported(String name) => _exportedVariables.contains(name);

  bool isFunctionExported(String name) => _exportedFunctions.contains(name);

  bool isNameref(String name) => _namerefs.containsKey(name);

  String? namerefTarget(String name) => _namerefs[name];

  DashFileDescriptorResource? allocatedFileDescriptor(int fd) =>
      _allocatedFileDescriptors[fd];

  int allocateFileDescriptor(DashFileDescriptorResource resource) {
    int candidate = 10;
    while (_allocatedFileDescriptors.containsKey(candidate)) {
      candidate += 1;
    }

    _allocatedFileDescriptors[candidate] = resource;
    return candidate;
  }

  void setAllocatedFileDescriptor(int fd, DashFileDescriptorResource resource) {
    _allocatedFileDescriptors[fd] = resource;
  }

  void closeAllocatedFileDescriptor(int fd) {
    _allocatedFileDescriptors.remove(fd);
  }

  String? trapAction(String name) => _traps[name];

  void setTrap(String name, String action) {
    _traps[name] = action;
    _notifyTrapListeners();
  }

  void clearTrap(String name) {
    _traps.remove(name);
    _notifyTrapListeners();
  }

  void addTrapListener(void Function() listener) {
    _trapListeners.add(listener);
  }

  void removeTrapListener(void Function() listener) {
    _trapListeners.remove(listener);
  }

  bool shellOptionEnabled(String name) => _shellOptions[name] ?? false;

  void setShellOption(String name, bool enabled) {
    if (enabled && (name == 'emacs' || name == 'vi')) {
      _shellOptions['emacs'] = false;
      _shellOptions['vi'] = false;
    }
    _shellOptions[name] = enabled;
  }

  bool shoptOptionEnabled(String name) => _shoptOptions[name] ?? false;

  void setShoptOption(String name, bool enabled) {
    _shoptOptions[name] = enabled;
  }

  void _notifyTrapListeners() {
    for (final void Function() listener in List<void Function()>.from(
      _trapListeners,
    )) {
      listener();
    }
  }

  void defineFunction(FunctionDefinition definition) {
    _functions[definition.name] = definition;
  }

  FunctionDefinition? functionNamed(String name) => _functions[name];

  void undefineFunction(String name) {
    _functions.remove(name);
    _exportedFunctions.remove(name);
  }

  void markFunctionExported(String name) {
    _exportedFunctions.add(name);
  }

  void unmarkFunctionExported(String name) {
    _exportedFunctions.remove(name);
  }

  void declareIndexedArray(String name) {
    _variables.remove(name);
    _namerefs.remove(name);
    _exportedVariables.remove(name);
    _associativeArrays.remove(name);
    _indexedArrays.putIfAbsent(name, () => <String, String>{});
  }

  void declareAssociativeArray(String name) {
    _variables.remove(name);
    _namerefs.remove(name);
    _exportedVariables.remove(name);
    _indexedArrays.putIfAbsent(name, () => <String, String>{});
    _associativeArrays.add(name);
  }

  bool hasIndexedArray(String name) => _indexedArrays.containsKey(name);

  bool isAssociativeArray(String name) => _associativeArrays.contains(name);

  bool hasIndexedArrayEntries(String name) =>
      (_indexedArrays[name]?.isNotEmpty ?? false);

  bool hasIndexedArrayElement(String name, String subscript) =>
      _indexedArrays[name]?.containsKey(subscript) ?? false;

  String? arrayElement(String name, String subscript) =>
      _indexedArrays[name]?[subscript];

  int? maxIndexedArrayIndex(String name) {
    int? maxIndex;
    for (final String key in _indexedArrays[name]?.keys ?? const <String>{}) {
      final int? index = int.tryParse(key);
      if (index == null) {
        continue;
      }
      if (maxIndex == null || index > maxIndex) {
        maxIndex = index;
      }
    }
    return maxIndex;
  }

  void setArrayElement(
    String name,
    String subscript,
    String value, {
    bool associative = false,
  }) {
    _variables.remove(name);
    _namerefs.remove(name);
    _exportedVariables.remove(name);
    _indexedArrays.putIfAbsent(name, () => <String, String>{})[subscript] =
        value;
    if (associative) {
      _associativeArrays.add(name);
    }
  }

  void unsetArrayElement(String name, String subscript) {
    final Map<String, String>? array = _indexedArrays[name];
    array?.remove(subscript);
    if (array != null && array.isEmpty) {
      _indexedArrays.remove(name);
      _associativeArrays.remove(name);
    }
  }

  List<String> indexedArrayValues(String name) =>
      _orderedIndexedArrayEntries(name)
          .map((MapEntry<String, String> entry) => entry.value)
          .toList(growable: false);

  List<String> indexedArrayKeys(String name) => _orderedIndexedArrayEntries(
    name,
  ).map((MapEntry<String, String> entry) => entry.key).toList(growable: false);

  void defineNameref(String name, String target) {
    _variables.remove(name);
    _indexedArrays.remove(name);
    _associativeArrays.remove(name);
    _exportedVariables.remove(name);
    _namerefs[name] = target;
  }

  void assignArray(
    String name,
    Map<String, String> values, {
    required bool associative,
  }) {
    _variables.remove(name);
    _namerefs.remove(name);
    _exportedVariables.remove(name);
    _indexedArrays[name] = <String, String>{...values};
    if (associative) {
      _associativeArrays.add(name);
    } else {
      _associativeArrays.remove(name);
    }
  }

  void pushLocalFrame() {
    _localFrames.add(<String, _ScopedVariableState>{});
  }

  void popLocalFrame() {
    if (_localFrames.isEmpty) {
      throw StateError('No local frame to pop');
    }

    final Map<String, _ScopedVariableState> frame = _localFrames.removeLast();
    for (final MapEntry<String, _ScopedVariableState> entry in frame.entries) {
      if (entry.value.wasScalarSet) {
        _variables[entry.key] = entry.value.scalarValue!;
      } else {
        _variables.remove(entry.key);
      }

      if (entry.value.wasArraySet) {
        _indexedArrays[entry.key] = <String, String>{
          ...entry.value.arrayValues!,
        };
      } else {
        _indexedArrays.remove(entry.key);
      }

      if (entry.value.wasAssociativeArray) {
        _associativeArrays.add(entry.key);
      } else {
        _associativeArrays.remove(entry.key);
      }

      if (entry.value.wasNamerefSet) {
        _namerefs[entry.key] = entry.value.namerefTarget!;
      } else {
        _namerefs.remove(entry.key);
      }

      if (entry.value.wasExported) {
        _exportedVariables.add(entry.key);
      } else {
        _exportedVariables.remove(entry.key);
      }
    }
  }

  void declareLocal(String name, {String? value, bool assignValue = false}) {
    if (_localFrames.isEmpty) {
      throw StateError('Local variables require an active local frame');
    }

    _saveLocalState(name);

    if (assignValue) {
      setVariable(name, value ?? '', exported: false);
      return;
    }

    if (!_variables.containsKey(name) &&
        !_indexedArrays.containsKey(name) &&
        !_namerefs.containsKey(name)) {
      _variables[name] = '';
      _exportedVariables.remove(name);
    }
  }

  void declareLocalArray(
    String name, {
    Map<String, String>? values,
    bool associative = false,
    bool assignValue = false,
  }) {
    if (_localFrames.isEmpty) {
      throw StateError('Local variables require an active local frame');
    }

    _saveLocalState(name);
    if (assignValue) {
      assignArray(name, values ?? <String, String>{}, associative: associative);
      return;
    }

    if (!_indexedArrays.containsKey(name)) {
      if (associative) {
        declareAssociativeArray(name);
      } else {
        declareIndexedArray(name);
      }
    }
  }

  void declareLocalNameref(String name, String target) {
    if (_localFrames.isEmpty) {
      throw StateError('Local variables require an active local frame');
    }

    _saveLocalState(name);
    defineNameref(name, target);
  }

  void updateWorkingDirectory(String path) {
    final Directory previous = _workingDirectory;
    _workingDirectory = Directory(path);
    _syncWorkingDirectoryVariables(oldPath: _variables['PWD'] ?? previous.path);
  }

  String resolvePath(String input) {
    if (input.isEmpty) {
      return workingDirectory.path;
    }

    final Uri baseUri = Uri.directory(workingDirectory.absolute.path);
    return baseUri.resolve(input).toFilePath();
  }

  Map<String, String> buildProcessEnvironment({Map<String, String>? overlay}) {
    final Map<String, String> combined = <String, String>{};

    for (final String name in _exportedVariables) {
      if (_variables.containsKey(name) && _isProcessEnvironmentName(name)) {
        combined[name] = _variables[name]!;
      }
    }

    void addVariables(Map<String, String> source, {bool force = false}) {
      source.forEach((String name, String value) {
        if (force || _isProcessEnvironmentName(name)) {
          combined[name] = value;
        }
      });
    }

    if (overlay != null) {
      addVariables(overlay, force: true);
    }

    for (final String name in _exportedFunctions) {
      final FunctionDefinition? definition = _functions[name];
      if (definition == null) {
        continue;
      }

      combined[_exportedFunctionEnvironmentName(name)] =
          '() {${definition.bodySource}}';
    }

    return combined;
  }

  void _syncWorkingDirectoryVariables({required String? oldPath}) {
    _variables['PWD'] = _workingDirectory.absolute.path;
    if (oldPath != null) {
      _variables['OLDPWD'] = oldPath;
    }
  }

  bool _isProcessEnvironmentName(String value) =>
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(value);

  String _resolveNamerefTarget(String name) {
    String current = name;
    final Set<String> seen = <String>{};
    while (_namerefs.containsKey(current) && !seen.contains(current)) {
      seen.add(current);
      current = _namerefs[current]!;
    }
    return current;
  }

  _ArrayReference? _parseArrayReference(String value) {
    final RegExpMatch? match = RegExp(
      r'^([A-Za-z_][A-Za-z0-9_]*)\[([^\]]+)\]$',
    ).firstMatch(value);
    if (match == null) {
      return null;
    }

    return _ArrayReference(match.group(1)!, match.group(2)!);
  }

  void _saveLocalState(String name) {
    final Map<String, _ScopedVariableState> frame = _localFrames.last;
    frame.putIfAbsent(
      name,
      () => _ScopedVariableState(
        wasScalarSet: _variables.containsKey(name),
        scalarValue: _variables[name],
        wasArraySet: _indexedArrays.containsKey(name),
        arrayValues: _indexedArrays.containsKey(name)
            ? <String, String>{..._indexedArrays[name]!}
            : null,
        wasAssociativeArray: _associativeArrays.contains(name),
        wasNamerefSet: _namerefs.containsKey(name),
        namerefTarget: _namerefs[name],
        wasExported: _exportedVariables.contains(name),
      ),
    );
  }

  List<MapEntry<String, String>> _orderedIndexedArrayEntries(String name) {
    final Map<String, String>? array = _indexedArrays[name];
    if (array == null || array.isEmpty) {
      return const <MapEntry<String, String>>[];
    }

    if (_associativeArrays.contains(name)) {
      return array.entries.toList(growable: false);
    }

    final List<MapEntry<String, String>> entries = array.entries.toList();
    entries.sort((
      MapEntry<String, String> left,
      MapEntry<String, String> right,
    ) {
      final int? leftIndex = int.tryParse(left.key);
      final int? rightIndex = int.tryParse(right.key);
      if (leftIndex != null && rightIndex != null) {
        return leftIndex.compareTo(rightIndex);
      }
      if (leftIndex != null) {
        return -1;
      }
      if (rightIndex != null) {
        return 1;
      }
      return left.key.compareTo(right.key);
    });
    return entries;
  }

  static bool _isValidProcessEnvironmentName(String value) =>
      RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(value);

  static Map<String, String> _mergedEnvironment(
    Map<String, String>? variables,
  ) {
    return <String, String>{...Platform.environment, ...?variables};
  }

  static Map<String, String> _initialVariables(Map<String, String>? variables) {
    final Map<String, String> merged = _mergedEnvironment(variables);
    merged.removeWhere(
      (String name, String value) => _exportedFunctionName(name) != null,
    );
    return merged;
  }

  static Map<String, FunctionDefinition> _importedFunctionDefinitions(
    Map<String, String>? variables,
  ) {
    final Map<String, FunctionDefinition> definitions =
        <String, FunctionDefinition>{};
    final Map<String, String> merged = _mergedEnvironment(variables);
    merged.forEach((String envName, String value) {
      final String? functionName = _exportedFunctionName(envName);
      if (functionName == null) {
        return;
      }

      final FunctionDefinition? definition = _decodeExportedFunction(
        functionName,
        value,
      );
      if (definition != null) {
        definitions[functionName] = definition;
      }
    });
    return definitions;
  }

  static String? _exportedFunctionName(String value) {
    final RegExpMatch? match = RegExp(
      r'^(?:BASH_FUNC_|DASH_FUNC_)([A-Za-z_][A-Za-z0-9_]*)%%$',
    ).firstMatch(value);
    return match?.group(1);
  }

  static String _exportedFunctionEnvironmentName(String name) =>
      'BASH_FUNC_${name}%%';

  static FunctionDefinition? _decodeExportedFunction(
    String name,
    String value,
  ) {
    if (!value.startsWith('()')) {
      return null;
    }

    try {
      final Program program = DashParser('$name$value').parse();
      if (program.statements.length != 1 ||
          program.statements.single is! FunctionDefinition) {
        return null;
      }

      final FunctionDefinition definition =
          program.statements.single as FunctionDefinition;
      return definition.name == name ? definition : null;
    } on DashSyntaxException {
      return null;
    }
  }

  static const Map<String, bool> _defaultShellOptions = <String, bool>{
    'allexport': false,
    'braceexpand': true,
    'emacs': false,
    'errexit': false,
    'errtrace': false,
    'functrace': false,
    'hashall': true,
    'histexpand': false,
    'history': false,
    'ignoreeof': false,
    'interactive-comments': true,
    'keyword': false,
    'monitor': false,
    'noclobber': false,
    'noexec': false,
    'noglob': false,
    'nolog': false,
    'notify': false,
    'nounset': false,
    'onecmd': false,
    'physical': false,
    'pipefail': false,
    'posix': false,
    'privileged': false,
    'verbose': false,
    'vi': false,
    'xtrace': false,
  };

  static const Map<String, bool> _defaultShoptOptions = <String, bool>{
    'dotglob': false,
    'expand_aliases': false,
    'failglob': false,
    'nocaseglob': false,
    'noexpand_translation': false,
    'nullglob': false,
    'sourcepath': true,
  };

  static const int _defaultUmaskValue = 0x12;

  static const Map<String, int?> _defaultSoftUlimits = <String, int?>{
    'f': null,
    'n': 1024,
    't': null,
    'u': 256,
  };

  static const Map<String, int?> _defaultHardUlimits = <String, int?>{
    'f': null,
    'n': 4096,
    't': null,
    'u': 512,
  };
}

final class _ArrayReference {
  const _ArrayReference(this.name, this.subscript);

  final String name;
  final String subscript;
}

final class _ScopedVariableState {
  const _ScopedVariableState({
    required this.wasScalarSet,
    required this.scalarValue,
    required this.wasArraySet,
    required this.arrayValues,
    required this.wasAssociativeArray,
    required this.wasNamerefSet,
    required this.namerefTarget,
    required this.wasExported,
  });

  final bool wasScalarSet;
  final String? scalarValue;
  final bool wasArraySet;
  final Map<String, String>? arrayValues;
  final bool wasAssociativeArray;
  final bool wasNamerefSet;
  final String? namerefTarget;
  final bool wasExported;
}
