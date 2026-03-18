import 'environment.dart';

/// Immutable snapshot of a [DashEnvironment]'s state at a point in time.
///
/// Used by Forge to capture environment state before and after thread
/// execution, enabling [EnvDelta] computation for state merging.
class EnvSnapshot {
  const EnvSnapshot({
    required this.vars,
    required this.exportedVars,
    required this.indexedArrays,
    required this.associativeArrayNames,
    required this.workingDir,
    required this.shellOptions,
    required this.shoptOptions,
    required this.aliases,
  });

  /// Capture the current state of a [DashEnvironment].
  factory EnvSnapshot.from(DashEnvironment env) {
    return EnvSnapshot(
      vars: env.snapshot(),
      exportedVars: env.exportedVariablesSnapshot(),
      indexedArrays: env.indexedArraysSnapshot(),
      associativeArrayNames: env.associativeArraysSnapshot(),
      workingDir: env.workingDirectory.path,
      shellOptions: env.shellOptionsSnapshot(),
      shoptOptions: env.shoptOptionsSnapshot(),
      aliases: env.aliasesSnapshot(),
    );
  }

  /// All scalar variables.
  final Map<String, String> vars;

  /// Names of exported variables.
  final Set<String> exportedVars;

  /// Indexed and associative arrays (name → subscript → value).
  final Map<String, Map<String, String>> indexedArrays;

  /// Names of arrays that are associative (vs. indexed).
  final Set<String> associativeArrayNames;

  /// Working directory path.
  final String workingDir;

  /// Shell options (set -o).
  final Map<String, bool> shellOptions;

  /// Shopt options.
  final Map<String, bool> shoptOptions;

  /// Command aliases.
  final Map<String, String> aliases;

  /// Compute the difference between this snapshot and [other].
  ///
  /// Returns an [EnvDelta] describing what changed from `this` to [other].
  EnvDelta diff(EnvSnapshot other) {
    // Variables
    final addedVars = <String, String>{};
    final changedVars = <String, String>{};
    final removedVars = <String>[];

    for (final entry in other.vars.entries) {
      if (!vars.containsKey(entry.key)) {
        addedVars[entry.key] = entry.value;
      } else if (vars[entry.key] != entry.value) {
        changedVars[entry.key] = entry.value;
      }
    }
    for (final key in vars.keys) {
      if (!other.vars.containsKey(key)) {
        removedVars.add(key);
      }
    }

    // Exports
    final addedExports = other.exportedVars.difference(exportedVars);
    final removedExports = exportedVars.difference(other.exportedVars);

    // Arrays
    final addedArrays = <String, Map<String, String>>{};
    final changedArrays = <String, Map<String, String>>{};
    final removedArrays = <String>[];

    for (final entry in other.indexedArrays.entries) {
      if (!indexedArrays.containsKey(entry.key)) {
        addedArrays[entry.key] = Map.unmodifiable(entry.value);
      } else if (!_mapsEqual(indexedArrays[entry.key]!, entry.value)) {
        changedArrays[entry.key] = Map.unmodifiable(entry.value);
      }
    }
    for (final key in indexedArrays.keys) {
      if (!other.indexedArrays.containsKey(key)) {
        removedArrays.add(key);
      }
    }

    // Working directory
    final workingDirChanged =
        workingDir != other.workingDir ? other.workingDir : null;

    // Shell options
    final shellOptionChanges = <String, bool>{};
    for (final entry in other.shellOptions.entries) {
      if (shellOptions[entry.key] != entry.value) {
        shellOptionChanges[entry.key] = entry.value;
      }
    }

    // Shopt options
    final shoptOptionChanges = <String, bool>{};
    for (final entry in other.shoptOptions.entries) {
      if (shoptOptions[entry.key] != entry.value) {
        shoptOptionChanges[entry.key] = entry.value;
      }
    }

    // Aliases
    final addedAliases = <String, String>{};
    final removedAliases = <String>[];
    for (final entry in other.aliases.entries) {
      if (!aliases.containsKey(entry.key) ||
          aliases[entry.key] != entry.value) {
        addedAliases[entry.key] = entry.value;
      }
    }
    for (final key in aliases.keys) {
      if (!other.aliases.containsKey(key)) {
        removedAliases.add(key);
      }
    }

    return EnvDelta(
      addedVars: addedVars,
      changedVars: changedVars,
      removedVars: removedVars,
      addedExports: addedExports,
      removedExports: removedExports,
      addedArrays: addedArrays,
      changedArrays: changedArrays,
      removedArrays: removedArrays,
      workingDir: workingDirChanged,
      shellOptionChanges: shellOptionChanges,
      shoptOptionChanges: shoptOptionChanges,
      addedAliases: addedAliases,
      removedAliases: removedAliases,
    );
  }

  static bool _mapsEqual(Map<String, String> a, Map<String, String> b) {
    if (a.length != b.length) return false;
    for (final entry in a.entries) {
      if (b[entry.key] != entry.value) return false;
    }
    return true;
  }
}

/// Describes changes between two [EnvSnapshot]s.
///
/// Used by Forge to merge environment mutations from ThreadActors
/// back into the Kernel's Dash environment.
class EnvDelta {
  const EnvDelta({
    this.addedVars = const {},
    this.changedVars = const {},
    this.removedVars = const [],
    this.addedExports = const {},
    this.removedExports = const {},
    this.addedArrays = const {},
    this.changedArrays = const {},
    this.removedArrays = const [],
    this.workingDir,
    this.shellOptionChanges = const {},
    this.shoptOptionChanges = const {},
    this.addedAliases = const {},
    this.removedAliases = const [],
  });

  /// New variables not present in the original snapshot.
  final Map<String, String> addedVars;

  /// Variables that existed but changed value.
  final Map<String, String> changedVars;

  /// Variables that were removed.
  final List<String> removedVars;

  /// Newly exported variable names.
  final Set<String> addedExports;

  /// Variables that lost their export flag.
  final Set<String> removedExports;

  /// New arrays not present in the original.
  final Map<String, Map<String, String>> addedArrays;

  /// Arrays that changed.
  final Map<String, Map<String, String>> changedArrays;

  /// Arrays that were removed.
  final List<String> removedArrays;

  /// New working directory, or null if unchanged.
  final String? workingDir;

  /// Shell option changes (name → new value).
  final Map<String, bool> shellOptionChanges;

  /// Shopt option changes (name → new value).
  final Map<String, bool> shoptOptionChanges;

  /// Added or changed aliases.
  final Map<String, String> addedAliases;

  /// Removed alias names.
  final List<String> removedAliases;

  /// Whether this delta contains any changes.
  bool get isEmpty =>
      addedVars.isEmpty &&
      changedVars.isEmpty &&
      removedVars.isEmpty &&
      addedExports.isEmpty &&
      removedExports.isEmpty &&
      addedArrays.isEmpty &&
      changedArrays.isEmpty &&
      removedArrays.isEmpty &&
      workingDir == null &&
      shellOptionChanges.isEmpty &&
      shoptOptionChanges.isEmpty &&
      addedAliases.isEmpty &&
      removedAliases.isEmpty;

  /// Apply this delta to a [DashEnvironment].
  void applyTo(DashEnvironment env) {
    // Remove variables
    for (final name in removedVars) {
      env.unsetVariable(name);
    }

    // Add and change variables
    for (final entry in addedVars.entries) {
      env.setVariable(entry.key, entry.value);
    }
    for (final entry in changedVars.entries) {
      env.setVariable(entry.key, entry.value);
    }

    // Exports
    for (final name in addedExports) {
      env.markExported(name);
    }
    for (final name in removedExports) {
      env.unmarkExported(name);
    }

    // Arrays — remove, then add/change
    for (final name in removedArrays) {
      env.unsetVariable(name);
    }
    for (final entry in addedArrays.entries) {
      // Clear and set all elements
      env.unsetVariable(entry.key);
      for (final elem in entry.value.entries) {
        env.setArrayElement(entry.key, elem.key, elem.value);
      }
    }
    for (final entry in changedArrays.entries) {
      env.unsetVariable(entry.key);
      for (final elem in entry.value.entries) {
        env.setArrayElement(entry.key, elem.key, elem.value);
      }
    }

    // Working directory
    if (workingDir != null) {
      env.updateWorkingDirectory(workingDir!);
    }

    // Shell options
    for (final entry in shellOptionChanges.entries) {
      env.setShellOption(entry.key, entry.value);
    }

    // Shopt options
    for (final entry in shoptOptionChanges.entries) {
      env.setShoptOption(entry.key, entry.value);
    }

    // Aliases
    for (final name in removedAliases) {
      env.removeAlias(name);
    }
    for (final entry in addedAliases.entries) {
      env.setAlias(entry.key, entry.value);
    }
  }

  /// Convert to a JSON-serializable map.
  Map<String, dynamic> toJson() => {
    if (addedVars.isNotEmpty) 'added_vars': addedVars,
    if (changedVars.isNotEmpty) 'changed_vars': changedVars,
    if (removedVars.isNotEmpty) 'removed_vars': removedVars,
    if (addedExports.isNotEmpty) 'added_exports': addedExports.toList(),
    if (removedExports.isNotEmpty)
      'removed_exports': removedExports.toList(),
    if (addedArrays.isNotEmpty) 'added_arrays': addedArrays,
    if (changedArrays.isNotEmpty) 'changed_arrays': changedArrays,
    if (removedArrays.isNotEmpty) 'removed_arrays': removedArrays,
    if (workingDir != null) 'working_dir': workingDir,
    if (shellOptionChanges.isNotEmpty)
      'shell_option_changes': shellOptionChanges,
    if (shoptOptionChanges.isNotEmpty)
      'shopt_option_changes': shoptOptionChanges,
    if (addedAliases.isNotEmpty) 'added_aliases': addedAliases,
    if (removedAliases.isNotEmpty) 'removed_aliases': removedAliases,
  };
}
