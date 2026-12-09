import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

/// Existing UI files that directly import `package:supabase_flutter` or
/// `lib/repositories/` as of the initial import-boundary check.
///
/// New UI files must depend on services/viewmodels rather than Supabase or
/// repositories directly. When a file below is refactored to remove its
/// boundary-crossing import, remove it from this allowlist too.
const _legacyBoundaryAllowlist = <String>{
  'lib/ui/guest_clips_guard.dart',
  'lib/ui/screens/mobile_main_screen.dart',
  'lib/ui/screens/mobile_settings_screen.dart',
  'lib/ui/screens/mobile_welcome_screen.dart',
  'lib/ui/screens/spotlight_screen.dart',
  'lib/ui/viewmodels/mobile_main_viewmodel.dart',
  'lib/ui/viewmodels/spotlight_viewmodel.dart',
  'lib/ui/widgets/account_link_recovery_dialog.dart',
  'lib/ui/widgets/auth_panel.dart',
  'lib/ui/widgets/cached_clipboard_image.dart',
  'lib/ui/widgets/cloud_access_guard.dart',
  'lib/ui/widgets/settings_panel.dart',
};

final _directivePattern = RegExp(
  r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''',
  multiLine: true,
);
final _blockCommentPattern = RegExp(r'/\*[\s\S]*?\*/');
final _lineCommentPattern = RegExp(r'//.*$', multiLine: true);

bool _isForbiddenImport(String filePath, String uri) {
  if (uri == 'package:supabase_flutter/supabase_flutter.dart' ||
      uri.startsWith('package:supabase_flutter/')) {
    return true;
  }
  if (uri.startsWith('package:ghostcopy/repositories/')) {
    return true;
  }
  if (!uri.contains(':')) {
    final resolved = p.posix.normalize(
      p.posix.join(p.posix.dirname(filePath), uri),
    );
    if (resolved == 'lib/repositories' ||
        resolved.startsWith('lib/repositories/')) {
      return true;
    }
  }
  return false;
}

List<String> _findForbiddenImports(File file, String relativePath) {
  final stripped = file
      .readAsStringSync()
      .replaceAll(_blockCommentPattern, '')
      .replaceAll(_lineCommentPattern, '');
  final violations = <String>[];
  for (final match in _directivePattern.allMatches(stripped)) {
    final uri = match.group(1)!;
    if (_isForbiddenImport(relativePath, uri)) {
      violations.add(uri);
    }
  }
  return violations;
}

void main() {
  test('lib/ui/ does not introduce new Supabase or repository imports', () {
    final uiDir = Directory('lib/ui');
    expect(
      uiDir.existsSync(),
      isTrue,
      reason: 'Run tests from the repository root containing lib/ui/.',
    );

    final dartFiles =
        uiDir
            .listSync(recursive: true)
            .whereType<File>()
            .where((file) => file.path.endsWith('.dart'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));

    final foundViolations = <String, List<String>>{};
    for (final file in dartFiles) {
      final relativePath = p.posix.normalize(
        p.relative(file.path).replaceAll(r'\', '/'),
      );
      final violations = _findForbiddenImports(file, relativePath);
      if (violations.isNotEmpty) {
        foundViolations[relativePath] = violations;
      }
    }

    final unexpected =
        foundViolations.keys
            .where((path) => !_legacyBoundaryAllowlist.contains(path))
            .toList()
          ..sort();

    expect(
      unexpected,
      isEmpty,
      reason:
          'New files under lib/ui/ must not import package:supabase_flutter '
          'or lib/repositories/:\n'
          '${unexpected.map((f) => '  - $f -> ${foundViolations[f]!.join(', ')}').join('\n')}',
    );

    final staleAllowlist =
        _legacyBoundaryAllowlist
            .where((path) => !foundViolations.containsKey(path))
            .toList()
          ..sort();

    expect(
      staleAllowlist,
      isEmpty,
      reason:
          'Remove cleaned-up files from _legacyBoundaryAllowlist:\n'
          '${staleAllowlist.map((f) => '  - $f').join('\n')}',
    );
  });
}
