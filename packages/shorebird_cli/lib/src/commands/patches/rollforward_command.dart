import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/commands/patches/patch_rollback_state_command.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';

/// {@template rollforward_command}
/// Rolls forward (reactivates) a previously rolled-back patch on a release.
/// The same patch number and artifact become eligible again. Protocol 3
/// requires an explicit reassignment for grants retired by rollback.
///
/// Sample usage:
/// ```sh
/// shorebird patches rollforward --release-version=1.0.0+1 --patch-number=1
/// ```
/// {@endtemplate}
class RollforwardCommand extends PatchRollbackStateCommand {
  /// {@macro rollforward_command}
  RollforwardCommand();

  @override
  String get name => 'rollforward';

  @override
  bool get targetIsRolledBack => false;

  @override
  String get verb => 'roll forward';

  @override
  String get pastParticiple => 'rolled forward';

  @override
  String get descriptionLead =>
      'Rolls forward (reactivates) a previously rolled-back patch.';

  @override
  String get requireChangeHelp =>
      'Exit with a non-zero status if the patch is already active. '
      'Without this flag, an already active patch is reported and '
      'exits successfully. This flag applies only to protocol 1 and 2.';

  @override
  String alreadyInStateMessage(int patchNumber) =>
      'Patch $patchNumber is already active (not rolled back).';

  @override
  Future<bool> changePatchState({
    required String appId,
    required int releaseId,
    required int patchId,
    required int patchNumber,
    List<ReleasePlatform>? platforms,
  }) => codePushClientWrapper.rollforwardPatch(
    appId: appId,
    releaseId: releaseId,
    patchId: patchId,
    patchNumber: patchNumber,
    platforms: platforms,
  );

  @override
  Future<PatchGroupRollbackResult> changePatchGroupState({
    required String appId,
    required String groupName,
    List<ReleasePlatform>? platforms,
  }) async {
    final response = await codePushClientWrapper.codePushClient
        .rollforwardPatchGroup(
          appId: appId,
          groupName: groupName,
          platforms: platforms,
        );
    return (
      patchIds: response.patchIds,
      releaseVersions: response.releaseVersions,
      cacheRefreshFailed: response.cacheRefreshFailed,
    );
  }
}
