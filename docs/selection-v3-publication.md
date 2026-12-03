# Publish a protocol 3 release and patch

Use a production hardened Shorebird toolchain with its verified artifact
catalog and compiled release-root pin. Select `hardened-diversified` for an
interpreter build only when the toolchain and its private diversification
configuration agree. Use the same producer and its authorized build signer for
the release and patch.

Use an HTTPS release server and auth service. For a disposable server, use a
matching hostname on its TLS certificate and set
`SHOREBIRD_PUBLICATION_CA_FILE` to the disposable CA PEM. The CLI confines
that CA to the configured HTTPS API and auth origins. Other artifact origins
use their normal CA roots. Upload and download grants carry their own
credentials. The CLI sends no API credential to storage.


For an installed app that uses a private update-service CA, put the canonical
padded base64 of its DER root certificate in the top-level
`update_service_ca_der` field in the source `shorebird.yaml`. Set the explicit
`base_url` to the update service's canonical HTTPS origin and optional
deployment prefix. The build signs the CA with the rest of the configuration.
An IP-literal origin needs the matching IP address in the service
certificate's subject alternative names. The CLI's publication CA file is a
separate local setting. Shipping, replacing or removing an installed CA
requires a new signed native release.

## Disposable Linux release

Set the variables below in a clean shell running in a disposable app project.
Place the editor token in the process environment through your private
credential loader. Use a temporary, user-owned configuration directory so the
release server selection cannot replace an existing CLI configuration.

```sh
export XDG_CONFIG_HOME=/private/p4/cli-config
export SHOREBIRD_HOSTED_URL=https://localhost:8443
export AUTH_SERVICE_URL=https://localhost:8443/auth
export SHOREBIRD_PUBLICATION_CA_FILE=/private/p4/ca.pem
export SHOREBIRD_RELEASE_TRUST=/private/p4/build-trust.json
export SHOREBIRD_BUILD_MANIFEST_SIGNER='["/private/p4/sign-build-manifest"]'
export SHOREBIRD_BUILD_MANIFEST_SIGNER_KEY_ID='sha256:YOUR_BUILD_SIGNER_FINGERPRINT'
```

Replace the build signer fingerprint with 64 lowercase hexadecimal digits.
The JSON argv adapter receives `--role build-manifest --key-id ID --message TEXT`
and prints one standard-base64 Ed25519 signature. Its environment contains
process lookup and temporary-directory settings. Name any KMS settings the
adapter needs explicitly with `SHOREBIRD_BUILD_MANIFEST_SIGNER_ENV`, such as
`AWS_PROFILE,AWS_CONFIG_FILE`. Treat that list as part of the signer
configuration. The Flutter build tools also support `SHOREBIRD_BUILD_MANIFEST_SIGNING_KEY`
with the producer's private build key file. Use a separate key for each of
the root, build, online-selection and patch-artifact roles.

Configure the server's private `SHOREBIRD_SELECTION_V3_CONFIG` with
`audience` equal to the HTTPS origin and one entry in `apps` for the UUID in
`shorebird.yaml`. Supply its independent root pin and build-delegation floor.
Under `releases`, configure the release version with the online signer ID
and argv and a random 32-byte standard-base64 `native_master`. Use
`SERVER_TLS_CERT_FILE` and `SERVER_TLS_KEY_FILE` with that server identity.
Set `SERVER_BASE_URL` to the same origin so its local storage grants also
use TLS.

Include `shorebird.yaml` as an app asset. For this example, set the app's
UUID, `base_url: https://localhost:8443` and
`aot_patch_app_build_id: 1.0.0+1`. The build defaults to selection protocol
3. The bundled file contains strict update verification and the exact build
ID. A legacy RSA key is optional.

```sh
shorebird release linux --build-name 1.0.0 --build-number 1 --stage-only
```

Use the protected Linux installer and receipt described in
`docs/HARDENING_P3_IMPLEMENTATION.md` in the workspace. Install the exact
built bundle under an installer-controlled root and run final verification
with the intended non-root app credentials. For example, the finalized
package can live at `/opt/p4-example` in a disposable Linux environment.

Create a JSON role policy with exactly `expires_at`, `roles` and
`revoked_key_ids`. Use Unix seconds encoded as a string and the frozen
`patch-artifact` and `online-selection` key records for this release. Point
`SHOREBIRD_UPDATE_ROLE_POLICY` at that public JSON file.

```sh
export SHOREBIRD_UPDATE_ROLE_POLICY=/private/p4/update-role-policy.json
shorebird release-finalize --platform linux --release-version 1.0.0+1 \
  --arch x86_64 --final-host linux=/opt/p4-example \
  --authority-work-dir /private/p4/approval
```

The approval directory contains `request.json`, `trust.json`,
`preconditions.json`, `prior.json`, `evidence.json`, and
`final-hosts.json`. The exact primary and supplement snapshots are included.
The command verifies the installed host and the stored package before it
writes the request. For a multi-architecture desktop release, stage each
build and pass the complete architecture list. Set
`--final-host=PLATFORM/ARCH=PATH` for separate host packages.

## Offline approval

On the operator's signing host, use the independently configured compiled
pin and the existing persistent issuer registry. Verify final package evidence
with an independently configured Shorebird install and its local native
package verifier. The issuer invokes the package verifier with `--primary`,
`--scope`, and `--supplement` when present. Configure it with this argv
prefix. The verifier writes the verified compiled YAML to stdout and
rejects `--json`.

```text
["/absolute/path/to/shorebird", "release-package-verify", "--request-dir", "/private/p4/approval"]
```

Run `scripts/selection_v3_issue.py issue` from the workspace with the independent
`--pin`, the prepared `--trust`, `--request` and `--evidence` paths, and the
`--expected-generation` and `--expected-delegation-sha256` values from
`preconditions.json`. For the initial release use generation `0` and omit
the digest argument. Pass `--draft-platform linux`,
`--registry-dir /private/p4/offline-registry`, the package verifier argv
above as `--package-verifier`, and the authorized external `--signer
'KEY_ID=ARGV_JSON'` arguments for the threshold. Write
`--output /private/p4/approval/delegation.json`. Each signer must restrict
its command to the root role. For a disposable file-backed signer use the
reference `release_trust.py sign` command configured with
`--signer-role root` and an operator-owned private key outside the checkout.

```sh
shorebird release-finalize --platform linux --release-version 1.0.0+1 \
  --arch x86_64 --final-host linux=/opt/p4-example \
  --authority-work-dir /private/p4/approval \
  --authority-envelope /private/p4/approval/delegation.json
```

An automated offline workflow may set `SHOREBIRD_UPDATE_AUTHORITY_ISSUER` to
an absolute command argv JSON. It receives `--request-dir` and returns the
root-signed envelope on stdout. It runs without inherited publisher
credentials. Configure its own connection to the operator or signer and use
the same verifier. The CLI validates its response against the independent
pin, exact release and full target vector before registration. A signed
iOS IPA, macOS app, Windows directory or complete Android APK can be passed
as the final host for the corresponding platform using the same options.
A staged AAR requires the Android APK that embeds it. A staged App.xcframework
requires the exported iOS IPA that embeds it. Pass the consuming APK or IPA
with `--final-host`. The root approval continues to bind the original component
archive bytes. For iOS, add
`ShorebirdInstallationKeyAccessGroup` with the value
`$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)` to the main target's
Info.plist before signing. Its sealed, expanded value must equal the main
executable's signed application identifier. For macOS, configure the outer
app's signing and provisioning to include the signed
`com.apple.application-identifier` entitlement. Use the supported Apple
distribution signature and its matching embedded profile. An actual
Apple-processed store package can establish its signed claims without an
embedded profile. A failed or interrupted finalization can be rerun with the same
host and approval directory. An active release is accepted on retry after its
architecture set, signed authority and immutable package associations match.

## Stock patch publication

Configure `SHOREBIRD_PATCH_ARTIFACT_SIGNER` with an absolute external
signer argv array and set `SHOREBIRD_PATCH_ARTIFACT_SIGNER_KEY_ID`. The
signer accepts `--role patch-artifact --key-id ID --message DOMAIN_AND_DIGEST`
and returns one standard-base64 Ed25519 signature. A disposable file-backed
test may use the reference `release_trust.py sign` command restricted with
`--signer-role patch-artifact`. The online signer uses its own key and role.

For a native patch, set the desired `aot_patch_license_type` in the source
configuration. For a paid variant use `pro` in this example. Build and
publish through the stock command.

```sh
shorebird patch linux --release-version 1.0.0+1 --variant pro --track stable \
  --publication-work-dir /private/p4/patch-pro-1
```

Pass the current `--mapping-revision=ARCH=REVISION` for each mapping you
replace. The initial revision is zero. A successful publication prints the
committed revision for each target. For example, pass
`--mapping-revision=aarch64=3 --mapping-revision=x86_64=9` to replace those
two targets. The command independently checks the server authority, producer,
original package and patch signer before preparing the patch. It then
reserves the patch number and saves the verified signed statements and
transports before staging and finalizing them.

Keep the recovery directory and rerun the same command against the same API
base, including its deployment prefix. Pass the same `--publication-work-dir`.
The CLI prints a private
directory when the option is omitted. Use that path on retry. It keeps the
original reservation and repeats any uncertain mutation using its original
request ID and body. For a new patch, use a new directory and the committed
mapping revisions from the last publication. Remove completed recovery
directories when their receipts and local transport snapshots are no longer
needed.

For Apple interpreter builds, configure the source interpreter profile and
base flavor/license. Supply the patch content key privately through
`SHOREBIRD_AOT_PATCH_KEY_HEX` and its public key ID separately. The server
requests the key from the publisher's configured HTTPS interpreter provider.
The artifact signature covers the original encrypted envelope, including any
fractional `aot_patch_offline_expires_at` timestamp. The statement's
integer-second deadline can only shorten that timestamp. Enrollment and
assignment still require the app backend's authenticated API.

For an audit record, keep app/release/target identifiers, generation and
statement digests, the installed host evidence and the actual command exit
status. Keep service credentials, presigned grants and key material in the
disposable environment.
