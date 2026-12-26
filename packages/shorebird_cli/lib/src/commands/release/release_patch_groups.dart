import 'package:shorebird_cli/src/shorebird_command.dart';

/// Patch groups are attached when the release platform is activated.
mixin ReleasePatchGroups on ShorebirdCommand {
  /// Adds the repeatable release membership option.
  void addPatchGroupOption() {
    argParser.addMultiOption(
      'patch-group',
      splitCommas: false,
      help:
          'Attach the release to a patch group on activation. '
          'May be repeated up to 10 times. For a draft, pass this option '
          'to shorebird release-finalize.',
    );
  }

  /// The validated names to include in the activation request.
  List<String> get patchGroups {
    final groups = results['patch-group'] as List<String>? ?? const [];
    if (groups.length > 10) {
      usageException('--patch-group accepts at most 10 groups.');
    }
    final names = groups.map((group) => group.trim()).toList();
    for (final name in names) {
      if (name.isEmpty) usageException('--patch-group cannot be empty.');
      if (name == '.' ||
          name == '..' ||
          RegExp(r'[/\\\x00-\x1f\x7f]').hasMatch(name)) {
        usageException('Invalid patch group name.');
      }
    }
    return names;
  }
}
