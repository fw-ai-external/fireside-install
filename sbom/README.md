# SBOMs for Fireside aws/v0.1.5

SPDX SBOMs of this release, made by Trivy: one per image platform
(`<image>-<os>-<arch>.spdx.json`), one per VM image (`fireside-vm-<version>-<cloud>.spdx.json`)
and one per release file (`<file>.spdx.json`). The training image's is not published.

## Verify

With [cosign](https://docs.sigstore.dev/cosign/system_config/installation/) 3 and jq, in this directory.

1. The manifest, signed keyless, by the release workflow on tag fireside/aws/v0.1.5. Check the signer against Fireworks'
   documentation, not only against this file, which ships in the same repository:

   ```bash
   cosign verify-blob --bundle fireside-release.json.sigstore.json \
     --certificate-identity https://github.com/fw-ai/fireworks/.github/workflows/cd_rom_release_sign.yml@refs/tags/fireside/aws/v0.1.5 \
     --certificate-oidc-issuer https://token.actions.githubusercontent.com \
     fireside-release.json
   ```

2. The image and VM image SBOMs: the manifest lists their SHA-256.

   ```bash
   jq -r '.files | to_entries[] | select(.value.kind == "sbom") | "\(.value.sha256)  \(.key)"' \
     fireside-release.json | sha256sum -c
   ```

   Listed: `fireside-bij-linux-amd64.spdx.json`, `fireside-bij-linux-arm64.spdx.json`, `fireside-runtime-linux-amd64.spdx.json`, `fireside-runtime-linux-arm64.spdx.json`, `fireside-vm-0.1.5-aws.spdx.json`.

3. A release file's SBOM is attested to that file (from the GitHub Release). Check
   the attestation, that the file is the one the manifest lists, and that the
   `<file>.spdx.json` here is the SBOM the attestation carries. Run it as one
   chain: OK prints only if every check passes, the signature first, since the
   predicate is read from the bundle the signature covers.

   ```bash
   f=<file>
   cosign verify-blob-attestation --bundle "$f.spdx.sigstore.json" --type spdxjson \
     --certificate-identity https://github.com/fw-ai/fireworks/.github/workflows/cd_rom_release_sign.yml@refs/tags/fireside/aws/v0.1.5 \
     --certificate-oidc-issuer https://token.actions.githubusercontent.com \
     "$f" &&
     jq -r --arg f "$f" '.files[$f].sha256 + "  " + $f' fireside-release.json | sha256sum -c &&
     jq -r .dsseEnvelope.payload "$f.spdx.sigstore.json" | base64 -d | jq -S .predicate >predicate.json &&
     jq -S . "$f.spdx.json" | diff - predicate.json &&
     echo "$f.spdx.json: OK"
   ```
