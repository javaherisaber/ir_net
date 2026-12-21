import 'dart:io';

/// A POSIX sh for tests that run IRNet's shell scripts: /bin/sh, or on
/// Windows the one Git for Windows ships. Null when there is none.
final String? posixShell = _findPosixShell();

/// Why tests that need [posixShell] are skipped, or false to run them.
Object get skipWithoutPosixShell => posixShell == null ? 'needs a POSIX sh (on Windows, install Git for Windows)' : false;

String? _findPosixShell() {
  if (!Platform.isWindows) return File('/bin/sh').existsSync() ? '/bin/sh' : null;
  final candidates = <String>[];
  try {
    final r = Process.runSync('where', ['sh']);
    if (r.exitCode == 0) candidates.addAll('${r.stdout}'.split(RegExp(r'\r?\n')).map((l) => l.trim()));
  } catch (_) {}
  for (final root in [Platform.environment['ProgramFiles'], Platform.environment['ProgramW6432']]) {
    if (root != null) candidates.addAll(['$root\\Git\\bin\\sh.exe', '$root\\Git\\usr\\bin\\sh.exe']);
  }
  for (final c in candidates) {
    if (c.isNotEmpty && File(c).existsSync()) return c;
  }
  return null;
}
