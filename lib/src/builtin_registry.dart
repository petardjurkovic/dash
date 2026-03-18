import 'interpreter.dart';

/// Callback signature for externally-registered builtins.
///
/// Receives the command [name] and its [arguments].
/// Returns a [DashExecutionResult] with exit code, stdout/stderr bytes.
/// Return `null` to fall through to internal dispatch.
typedef ExternalBuiltinHandler = Future<DashExecutionResult?> Function(
  String name,
  List<String> arguments,
);

/// Registry for external builtins that can be injected into the Dash
/// interpreter.
///
/// External builtins are checked before internal builtins during command
/// dispatch, allowing embedders (like Forge) to extend the shell with
/// custom commands without modifying the interpreter source.
///
/// ```dart
/// final registry = BuiltinRegistry();
/// registry.register('my_cmd', (name, args) async {
///   return DashExecutionResult(
///     exitCode: 0,
///     stdoutBytes: 'hello from my_cmd\n'.codeUnits,
///     stderrBytes: [],
///   );
/// });
///
/// final shell = DashShell(externalBuiltins: registry);
/// ```
class BuiltinRegistry {
  final Map<String, ExternalBuiltinHandler> _handlers = {};

  /// Register a handler for a builtin command.
  ///
  /// If a handler already exists for [name], it is replaced.
  void register(String name, ExternalBuiltinHandler handler) {
    _handlers[name] = handler;
  }

  /// Unregister a builtin command.
  void unregister(String name) {
    _handlers.remove(name);
  }

  /// Check if a name is registered as an external builtin.
  bool isRegistered(String name) => _handlers.containsKey(name);

  /// Look up the handler for a command. Returns null if not registered.
  ExternalBuiltinHandler? lookup(String name) => _handlers[name];

  /// All registered builtin names.
  Iterable<String> get names => _handlers.keys;
}
