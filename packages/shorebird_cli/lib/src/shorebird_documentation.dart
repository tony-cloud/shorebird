// cspell:words swiftobjective ckotlinjava havent
import 'package:mason_logger/mason_logger.dart';

/// Link to the open Shorebird repository.
const openShorebirdRepositoryUrl = 'https://github.com/tony-cloud/shorebird';

/// Link to the open Shorebird issue tracker.
const openShorebirdIssueUrl = '$openShorebirdRepositoryUrl/issues/new';

/// Link to the open Shorebird documentation page.
const docsUrl = '$openShorebirdRepositoryUrl/blob/main/docs';

/// Link to the Flutter version page on the Shorebird documentation.
const flutterVersionUrl = '$docsUrl/getting-started/flutter-version';

/// Link to the supported Flutter versions section on the Shorebird
/// documentation.
const supportedFlutterVersionsUrl =
    '$flutterVersionUrl#supported-flutter-versions';

/// How to configure CI credentials for a self-hosted server.
const serviceAccountsUrl = '$docsUrl/account/api-keys/';

/// Link to the troubleshooting page on the Shorebird documentation.
const troubleshootingUrl = '$docsUrl/code-push/troubleshooting';

/// Link to the performance page section which explains what the link
/// percentage is and why a low one makes a patch run slower.
const linkPercentageUrl =
    '$docsUrl/code-push/performance/#link-percentage-and-slow-patches';

/// Link to the troubleshooting section which covers the
/// Unsupported class file major version
const unsupportedClassFileVersionUrl =
    '$troubleshootingUrl#unsupported-class-file-major-version-65';

/// Link to the troubleshooting section which provides more information about
/// what causes the asset changes warning and what to do about it.
const assetChangesTroubleshootingUrl =
    '''$troubleshootingUrl#your-app-contains-asset-changes-warning-when-creating-a-patch''';

/// Link to the troubleshooting section which provides more information about
/// what causes the native code changes warning and what to do about it.
const nativeChangesTroubleshootingUrl =
    '''$troubleshootingUrl#your-app-contains-native-changes-warning-when-creating-a-patch-even-though-you-havent-changed-swiftobjective-ckotlinjava-code''';

/// Extension to convert a string to a CLI link.
extension ToLink on String {
  /// Wraps the string in a link.
  String toLink() => link(uri: Uri.parse(this));
}
