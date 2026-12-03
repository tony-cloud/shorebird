import 'dart:io';

import 'package:mason_logger/mason_logger.dart';
import 'package:meta/meta.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/app_scoped_command.dart';
import 'package:shorebird_cli/src/commands/patches/patch_lookup.dart';
import 'package:shorebird_cli/src/commands/patches/patch_number_argument.dart';
import 'package:shorebird_cli/src/common_arguments.dart';
import 'package:shorebird_cli/src/formatters/formatters.dart';
import 'package:shorebird_cli/src/json_output.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/selection_v3/producer.dart';
import 'package:shorebird_cli/src/selection_v3/release_publication.dart';
import 'package:shorebird_cli/src/shorebird_command.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';
import 'package:shorebird_code_push_protocol/selection_v3.dart';

/// {@template patch_rollback_state_command}
/// Shared implementation of `shorebird patches rollback` and
/// `shorebird patches rollforward`, which set a patch's rolled-back state to
/// [targetIsRolledBack] and differ only in wording and the API call.
/// {@endtemplate}
abstract class PatchRollbackStateCommand extends ShorebirdCommand
    with AppScopedCommand, PatchNumberArgument, PatchLookup {
  /// {@macro patch_rollback_state_command}
  PatchRollbackStateCommand() {
    argParser
      ..addOption(
        CommonArguments.releaseVersionArg.name,
        help: CommonArguments.patchReleaseVersionDescription,
        mandatory: true,
      )
      ..addOption(
        CommonArguments.patchNumberArg.name,
        help: 'The patch number to $verb (e.g. "1").',
        mandatory: true,
      );
    addAppScopeOptions();
    argParser.addFlag(
      'require-change',
      help: requireChangeHelp,
      negatable: false,
    );
  }

  /// The rolled-back state this command puts the patch in.
  @protected
  bool get targetIsRolledBack;

  /// The verb, as in "roll back" or "roll forward".
  @protected
  String get verb;

  /// The past participle, as in "rolled back" or "rolled forward".
  @protected
  String get pastParticiple;

  /// The first line of [description].
  @protected
  String get descriptionLead;

  /// Help for the `--require-change` flag.
  @protected
  String get requireChangeHelp;

  /// Reported when the patch was already in the target state.
  @protected
  String alreadyInStateMessage(int patchNumber);

  /// Asks the server to change the patch's state. Returns whether it changed.
  @protected
  Future<bool> changePatchState({
    required String appId,
    required int releaseId,
    required int patchId,
    required int patchNumber,
  });

  @override
  String get description =>
      '$descriptionLead\n\n'
      'Example output:\n'
      '  Patch 1 on release 1.0.0+1 has been $pastParticiple.\n'
      '  ID:          42\n'
      '  Number:      1\n'
      '  Track:       stable\n'
      '  Rolled back: ${targetIsRolledBack ? 'yes' : 'no'}\n\n'
      '${ShorebirdCommand.jsonHint(
        'shorebird patches $name --release-version 1.0.0+1 '
        '--patch-number 1 --app-id <id> --json',
      )}';

  @override
  Future<int> run() async {
    final (:appId, :errorCode) = await resolveAppId();
    if (errorCode != null) return errorCode;

    final releaseVersion =
        results[CommonArguments.releaseVersionArg.name] as String;
    final (:patchNumber, errorCode: patchNumberError) = resolvePatchNumber();
    if (patchNumber == null) return patchNumberError!;

    final fetched = await fetchReleasePatches(
      appId: appId,
      releaseVersion: releaseVersion,
    );
    if (fetched.errorCode case final errorCode?) return errorCode;

    final (:patch, errorCode: lookupError) = findPatchOrReport(
      patches: fetched.patches,
      patchNumber: patchNumber,
      releaseVersion: releaseVersion,
    );
    if (patch == null) return lookupError!;

    final release = fetched.release!;
    if (release.selectionProtocol == 3) {
      if (results['require-change'] as bool) {
        return reportError(
          message: '--require-change is unavailable for protocol 3 releases.',
          hint:
              'Run without --require-change to receive the authority receipt.',
        );
      }
      return _changeV3(appId: appId, release: release, patch: patch);
    }

    // Only the POST can say whether the patch changed: the read above can go
    // stale, and the server answers 304 when there was nothing to do.
    late final bool changed;
    final changeError = await guardApiCall(
      () async => changed = await changePatchState(
        appId: appId,
        releaseId: release.id,
        patchId: patch.id,
        patchNumber: patch.number,
      ),
      code: JsonErrorCode.softwareError,
      message:
          'Failed to $verb patch $patchNumber of release "$releaseVersion".',
    );
    if (changeError != null) return changeError;

    if (!changed && results['require-change'] as bool) {
      return reportError(message: alreadyInStateMessage(patchNumber));
    }

    final updatedPatch = patch.copyWith(isRolledBack: targetIsRolledBack);

    if (isJsonMode) {
      emitJsonSuccess({
        'app_id': appId,
        'release_version': releaseVersion,
        'patch_number': patchNumber,
        'action': name,
        'changed': changed,
        'patch': updatedPatch.toJson(),
      });
      return ExitCode.success.code;
    }

    if (changed) {
      logger.success(
        'Patch $patchNumber on release $releaseVersion '
        'has been $pastParticiple.',
      );
    } else {
      logger.info(alreadyInStateMessage(patchNumber));
    }
    formatPatchDetails(updatedPatch).forEach(logger.info);
    return ExitCode.success.code;
  }

  Future<int> _changeV3({
    required String appId,
    required Release release,
    required ReleasePatch patch,
  }) async {
    final action = targetIsRolledBack
        ? SelectionV3PatchAction.rollback
        : SelectionV3PatchAction.rollforward;
    final client = codePushClientWrapper.codePushClient;
    final failure =
        'Failed to $verb patch ${patch.number} '
        'of release "${release.version}".';
    try {
      V3Producer.checkRevision(release);
      final producer = V3Producer.load();
      final identity = producer.release(appId, release.version);
      final remote = await client.getUpdateAuthority(
        appId: appId,
        releaseId: release.id,
      );
      requireV3(
        remote != null,
        'trust_unverified',
        'release has no registered update authority',
      );
      final authority = producer.verifyAuthority(remote!, identity);
      final patchId = '${patch.id}';
      final body = {...v3Mutation(authority), 'action': action.name};
      Future<SelectionV3Json> send() => client.changeV3PatchEligibility(
        appId: appId,
        releaseId: release.id,
        patchId: patchId,
        action: action,
        body: body,
      );

      late final SelectionV3Json receipt;
      try {
        receipt = await send();
      } on CodePushException catch (error) {
        if (error.statusCode != null) rethrow;
        // A transport failure may follow a commit. The same request can only
        // return its stored receipt or pass the original authority CAS.
        receipt = await send();
      }
      verifyV3Receipt(
        body,
        receipt,
        sameFields: {'patch_id': patchId, 'action': action.name},
      );
      if (isJsonMode) {
        emitJsonSuccess({
          'app_id': appId,
          'release_version': release.version,
          'patch_number': patch.number,
          'action': action.name,
          'receipt': receipt,
        });
      } else {
        logger.success(
          'Recorded ${action.name} for patch ${patch.number} on release '
          '${release.version} at authority generation '
          '${receipt['generation']}.',
        );
      }
      return ExitCode.success.code;
    } on CodePushException catch (error) {
      return reportApiError(
        error,
        code: JsonErrorCode.softwareError,
        message: failure,
      );
    } on SelectionV3Exception catch (error) {
      return reportError(
        code: JsonErrorCode.softwareError,
        exitCode: ExitCode.software.code,
        message: '$failure $error',
      );
    } on FileSystemException {
      return reportError(
        code: JsonErrorCode.softwareError,
        exitCode: ExitCode.software.code,
        message: '$failure Could not read the configured release trust bundle.',
      );
    }
  }
}
