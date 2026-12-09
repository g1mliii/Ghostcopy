import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// The UI layer reaches the backend through services and view models, never
/// by importing Supabase or a repository itself. That is what keeps screens
/// testable with mocked services, and it is the layering CLAUDE.md describes.
///
/// The files below already break the rule. They are listed one import at a
/// time so that this test only fails on a NEW violation: a new file, or a new
/// forbidden import in a file already listed. Moving one of these behind a
/// service is welcome - delete its line here when you do, and the test then
/// keeps it from coming back.
const _knownViolations = <String, Set<String>>{
  'lib/ui/guest_clips_guard.dart': {
    'lib/repositories/clipboard_repository.dart',
  },
  'lib/ui/screens/mobile_main_screen.dart': {
    'lib/repositories/clipboard_repository.dart',
  },
  'lib/ui/screens/mobile_settings_screen.dart': {
    'package:supabase_flutter',
    'lib/repositories/clipboard_repository.dart',
  },
  'lib/ui/screens/mobile_welcome_screen.dart': {'package:supabase_flutter'},
  'lib/ui/screens/spotlight_screen.dart': {
    'lib/repositories/clipboard_repository.dart',
  },
  'lib/ui/viewmodels/mobile_main_viewmodel.dart': {
    'lib/repositories/clipboard_repository.dart',
  },
  'lib/ui/viewmodels/spotlight_viewmodel.dart': {
    'package:supabase_flutter',
    'lib/repositories/clipboard_repository.dart',
  },
  'lib/ui/widgets/account_link_recovery_dialog.dart': {
    'package:supabase_flutter',
  },
  'lib/ui/widgets/auth_panel.dart': {
    'lib/repositories/clipboard_repository.dart',
  },
  'lib/ui/widgets/cached_clipboard_image.dart': {
    'lib/repositories/clipboard_repository.dart',
  },
  'lib/ui/widgets/cloud_access_guard.dart': {'package:supabase_flutter'},
  'lib/ui/widgets/settings_panel.dart': {
    'package:supabase_flutter',
    'lib/repositories/clipboard_repository.dart',
  },
};

final _directive = RegExp(
  r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''',
  multiLine: true,
);

/// The forbidden target [uri] names when imported from [file], or null.
///
/// [file] is the importing file, relative to the package root, with forward
/// slashes. [uri] is the directive's URI as written.
String? _forbiddenTarget(String file, String uri) {
  if (uri.startsWith('package:supabase_flutter/')) {
    return 'package:supabase_flutter';
  }
  final String resolved;
  if (uri.startsWith('package:ghostcopy/')) {
    resolved = 'lib/${uri.substring('package:ghostcopy/'.length)}';
  } else if (uri.contains(':')) {
    return null;
  } else {
    resolved = p.posix.normalize(p.posix.join(p.posix.dirname(file), uri));
  }
  return resolved.startsWith('lib/repositories/') ? resolved : null;
}

void main() {
  final uiFiles =
      Directory('lib/ui')
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.endsWith('.dart'))
          .map((f) => p.relative(f.path).replaceAll(r'\', '/'))
          .toList()
        ..sort();

  test('finds the UI sources', () {
    expect(uiFiles, isNotEmpty);
    expect(uiFiles, contains('lib/ui/screens/spotlight_screen.dart'));
  });

  test('lib/ui imports neither supabase_flutter nor lib/repositories', () {
    final unexpected = <String>[];
    for (final file in uiFiles) {
      final source = File(file).readAsStringSync();
      final allowed = _knownViolations[file] ?? const <String>{};
      for (final match in _directive.allMatches(source)) {
        final target = _forbiddenTarget(file, match.group(1)!);
        if (target != null && !allowed.contains(target)) {
          unexpected.add('$file imports $target');
        }
      }
    }
    expect(
      unexpected,
      isEmpty,
      reason:
          'UI code reaches Supabase and repositories through services or '
          'view models. Add a service method instead of importing these.',
    );
  });

  test('the allowlist holds no stale entries', () {
    // An entry whose import is gone would quietly re-permit it later.
    final stale = <String>[];
    for (final MapEntry(key: file, value: targets)
        in _knownViolations.entries) {
      final source = File(file).existsSync()
          ? File(file).readAsStringSync()
          : '';
      final found = _directive
          .allMatches(source)
          .map((m) => _forbiddenTarget(file, m.group(1)!))
          .whereType<String>()
          .toSet();
      for (final target in targets.difference(found)) {
        stale.add('$file no longer imports $target - remove it from the list');
      }
    }
    expect(stale, isEmpty);
  });

  test('resolves relative, package and SDK imports', () {
    expect(
      _forbiddenTarget(
        'lib/ui/widgets/x.dart',
        '../../repositories/clipboard_repository.dart',
      ),
      'lib/repositories/clipboard_repository.dart',
    );
    expect(
      _forbiddenTarget(
        'lib/ui/x.dart',
        'package:ghostcopy/repositories/impl/clipboard_repository.dart',
      ),
      'lib/repositories/impl/clipboard_repository.dart',
    );
    expect(
      _forbiddenTarget(
        'lib/ui/x.dart',
        'package:supabase_flutter/supabase_flutter.dart',
      ),
      'package:supabase_flutter',
    );
    expect(_forbiddenTarget('lib/ui/x.dart', '../services/x.dart'), isNull);
    expect(_forbiddenTarget('lib/ui/x.dart', 'dart:io'), isNull);
  });
}
