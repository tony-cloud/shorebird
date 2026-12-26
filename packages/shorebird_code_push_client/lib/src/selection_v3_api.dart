part of 'code_push_client.dart';

/// Patch eligibility operations supported by selection protocol 3.
enum SelectionV3PatchAction {
  /// Makes a verified patch eligible for selection.
  promote,

  /// Makes a patch ineligible and retires affected assignments.
  rollback,

  /// Restores eligibility for a previously rolled-back patch.
  rollforward,
}

/// Authenticated protocol 3 publisher operations. All control responses are
/// bounded and decoded with the frozen closed wire parser.
extension SelectionV3PublisherApi on CodePushClient {
  String _v3Release(String appId, int releaseId) =>
      '/apps/${Uri.encodeComponent(appId)}/releases/$releaseId';

  String _v3Patch(String appId, String patchId) =>
      '/apps/${Uri.encodeComponent(appId)}/patches/'
      '${Uri.encodeComponent(patchId)}';

  /// Retrieves the registered authority and its immutable upload associations.
  Future<SelectionV3Json?> getUpdateAuthority({
    required String appId,
    required int releaseId,
  }) async {
    try {
      return await _selectionV3(
        'GET',
        '${_v3Release(appId, releaseId)}/update-authority',
        'authority-editor-response',
      );
    } on CodePushNotFoundException {
      return null;
    }
  }

  /// Registers verified packages using the named authority CAS.
  Future<SelectionV3Json> putUpdateAuthority({
    required String appId,
    required int releaseId,
    required SelectionV3Json body,
  }) => _selectionV3(
    'PUT',
    '${_v3Release(appId, releaseId)}/update-authority',
    'authority-editor-response',
    requestKind: 'authority-put',
    body: body,
  );

  /// Allocates the release patch number under the authority precondition.
  Future<SelectionV3Json> reserveV3Patch({
    required String appId,
    required int releaseId,
    required SelectionV3Json body,
  }) => _selectionV3(
    'POST',
    '${_v3Release(appId, releaseId)}/patches',
    'reserve-response',
    requestKind: 'reserve-request',
    body: body,
  );

  /// Registers the independently signed statement before staging any bytes.
  Future<SelectionV3Json> createV3PatchArtifact({
    required String appId,
    required String patchId,
    required SelectionV3Json body,
  }) => _selectionV3(
    'POST',
    '${_v3Patch(appId, patchId)}/artifacts',
    'artifact-create-response',
    requestKind: 'artifact-create-request',
    body: body,
  );

  /// Writes the transport to the private staging grant with no API credentials.
  Future<void> uploadV3PatchArtifact(String url, String artifactPath) async {
    if (CodePushClient._invalidUploadUrlCharacters.hasMatch(url)) {
      throw const SelectionV3Exception('malformed', 'invalid HTTPS URL');
    }
    final uri = selectionV3HttpsUrl(url);
    final client = _uploadHttpClient ?? _storageHttpClientFactory();
    Future<void> transfer() async {
      final response = await _sendStorageRequestWithRetry(client, () async {
        final file = await http.MultipartFile.fromPath('file', artifactPath);
        return http.MultipartRequest('POST', uri)..files.add(file);
      });
      if (!response.isSuccess) {
        await response.stream.listen(null).cancel();
        throw _uploadFailed(response);
      }
      if ((response.contentLength ?? 0) > selectionV3ControlBytes) {
        await response.stream.listen(null).cancel();
        throw const CodePushUploadException(
          message: 'Staging receipt exceeds the byte limit.',
        );
      }
      var size = 0;
      await for (final bytes in response.stream) {
        size += bytes.length;
        if (size > selectionV3ControlBytes) {
          throw const CodePushUploadException(
            message: 'Staging receipt exceeds the byte limit.',
          );
        }
      }
    }

    try {
      await transfer().timeout(const Duration(minutes: 5));
    } on CodePushUploadException {
      rethrow;
    } on Exception {
      throw const CodePushUploadException(
        message: 'Could not upload the staged patch artifact.',
      );
    } finally {
      if (_uploadHttpClient == null) client.close();
    }
  }

  /// Finalizes the verified immutable transport.
  Future<SelectionV3Json> finalizeV3PatchArtifact({
    required String appId,
    required String patchId,
    required String artifactId,
    required SelectionV3Json body,
  }) => _selectionV3(
    'POST',
    '${_v3Patch(appId, patchId)}/artifacts/${Uri.encodeComponent(artifactId)}/finalize',
    'artifact-finalize-response',
    requestKind: 'artifact-finalize-request',
    body: body,
  );

  /// Changes platform eligibility under the verified release generation.
  Future<SelectionV3Json> activateV3Release({
    required String appId,
    required int releaseId,
    required SelectionV3Json body,
  }) async {
    final receipt = await _selectionV3(
      'PATCH',
      _v3Release(appId, releaseId),
      'activation-response',
      requestKind: 'activation-request',
      body: body,
    );
    requireV3(
      selectionV3JsonDigest(body['patch_groups']) ==
          selectionV3JsonDigest(receipt['patch_groups']),
      'scope_mismatch',
      'activation receipt has different patch groups',
    );
    return receipt;
  }

  /// Changes patch eligibility under the verified release generation.
  Future<SelectionV3Json> promoteV3Patch({
    required String appId,
    required int releaseId,
    required String patchId,
    required SelectionV3Json body,
  }) => changeV3PatchEligibility(
    appId: appId,
    releaseId: releaseId,
    patchId: patchId,
    action: SelectionV3PatchAction.promote,
    body: body,
  );

  /// Applies an eligibility action with an authority CAS and request UUID.
  Future<SelectionV3Json> changeV3PatchEligibility({
    required String appId,
    required int releaseId,
    required String patchId,
    required SelectionV3PatchAction action,
    required SelectionV3Json body,
  }) async {
    requireV3(
      body['action'] == action.name,
      'scope_mismatch',
      'patch action does not match the eligibility route',
    );
    return _selectionV3(
      'POST',
      '${_v3Release(appId, releaseId)}/patches/${Uri.encodeComponent(patchId)}/${action.name}',
      'patch-eligibility-response',
      requestKind: 'patch-eligibility-request',
      body: body,
    );
  }

  /// Publishes the mapping against a specific mapping revision and authority.
  Future<SelectionV3Json> mapV3Patch({
    required String appId,
    required int releaseId,
    required String variant,
    required SelectionV3Json body,
  }) => _selectionV3(
    'PUT',
    '${_v3Release(appId, releaseId)}/variants/${Uri.encodeComponent(variant)}',
    'mapping-response',
    requestKind: 'mapping-request',
    body: body,
  );

  Future<SelectionV3Json> _selectionV3(
    String method,
    String path,
    String responseKind, {
    String? requestKind,
    SelectionV3Json? body,
  }) async {
    final endpoint = selectionV3HttpsUrl('$_v1$path');
    final abort = Completer<void>();
    final request = http.AbortableRequest(
      method,
      endpoint,
      abortTrigger: abort.future,
    )..followRedirects = false;
    if (body != null) {
      validateSelectionV3Body(requestKind!, body);
      final bytes = utf8.encode(encodeSelectionV3Json(body));
      final limit = requestKind == 'authority-put'
          ? selectionV3AdmissionBytes
          : selectionV3ControlBytes;
      requireV3(
        bytes.length <= limit,
        'malformed',
        'control request exceeds byte limit',
      );
      request.headers['content-type'] = 'application/json';
      request.bodyBytes = bytes;
    }
    final timer = Timer(const Duration(seconds: 30), abort.complete);
    try {
      final response = await _httpClient.send(request);
      if (!response.isSuccess) {
        await response.stream.listen(null).cancel();
        throw _parseErrorResponse(response.statusCode, null);
      }
      if ((response.contentLength ?? 0) > selectionV3ControlBytes) {
        await response.stream.listen(null).cancel();
        throw const SelectionV3Exception(
          'malformed',
          'control response exceeds byte limit',
        );
      }
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in response.stream) {
        requireV3(
          bytes.length + chunk.length <= selectionV3ControlBytes,
          'malformed',
          'control response exceeds byte limit',
        );
        bytes.add(chunk);
      }
      return decodeSelectionV3Body(responseKind, bytes.takeBytes());
    } on http.ClientException {
      throw const CodePushException(
        message: 'Could not complete the selection protocol 3 operation.',
      );
    } on HttpException {
      throw const CodePushException(
        message: 'Could not complete the selection protocol 3 operation.',
      );
    } on TlsException {
      throw const CodePushException(
        message: 'Could not complete the selection protocol 3 operation.',
      );
    } on SocketException {
      throw const CodePushException(
        message: 'Could not reach the selection protocol 3 service.',
      );
    } finally {
      timer.cancel();
    }
  }
}
