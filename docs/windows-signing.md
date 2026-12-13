# Signing BoostBar for Windows

BoostBar for Windows is signed with **Microsoft Artifact Signing** (formerly Trusted Signing), a paid Azure service.
The Windows workflow signs on builds of `main` once the repository's variables name the signing account. Until then,
and on pull requests, builds stay unsigned as before.

What gets signed: `BoostBar.exe`, `BoostBarSaver.exe` (and so the four `.scr` copies of it in the screensaver pack),
`BoostBar-Setup.exe` and the uninstaller it writes. Microsoft's own WebView2 libraries are already signed by Microsoft.
`windows/sign.ps1` does the signing; `windows/build.ps1` calls it, and Inno Setup calls it for the installer.

## One-time setup (in Azure, by the account owner)

1. **Azure subscription.** Use a pay-as-you-go subscription. For a certificate in your own name, the billing account
   must be of type *Individual*, and its legal name and address must match your photo ID. The certificate shows that
   name. For a certificate in the company's name, use the company's billing account and organization validation instead.
2. **Artifact Signing account.** In the Azure portal, register the `Microsoft.CodeSigning` resource provider. Then create
   an Artifact Signing account on the Basic plan, in a region near you (for example East US). Billing starts when the
   account is created. Note the account name and its endpoint (East US is `https://eus.codesigning.azure.net/`).
3. **Identity validation.** In the account: Identity validations ▸ New identity ▸ Public. An individual is checked
   with Microsoft Entra Verified ID in the Authenticator app (photo ID and a face check).
4. **Certificate profile.** Once validation is complete: Certificate profiles ▸ Create ▸ Public Trust. Note its name.
5. **Sign-in for GitHub.** Microsoft Entra ID ▸ App registrations ▸ New registration (for example "BoostBar signing").
   In it, Certificates & secrets ▸ Federated credentials ▸ Add: *GitHub Actions deploying Azure resources*, organization
   `macsboost`, repository `BoostBar`, entity *Branch*, branch `main`. No client secret is needed.
6. **Permission to sign.** On the certificate profile (or the account): Access control (IAM) ▸ Add role assignment ▸
   *Artifact Signing Certificate Profile Signer* ▸ the app registration from step 5.

## Tell the workflow (in GitHub)

Repository Settings ▸ Secrets and variables ▸ Actions ▸ **Variables** (none of these are secret):

| Variable | Value |
|---|---|
| `AZURE_CLIENT_ID` | the app registration's Application (client) ID |
| `AZURE_TENANT_ID` | the Directory (tenant) ID |
| `AZURE_SUBSCRIPTION_ID` | the subscription ID |
| `AZURE_SIGNING_ENDPOINT` | the account's endpoint, for example `https://eus.codesigning.azure.net/` |
| `AZURE_SIGNING_ACCOUNT` | the Artifact Signing account name |
| `AZURE_SIGNING_PROFILE` | the certificate profile name |

The next build of `main` signs. Its "Check the signatures" step fails the build if any of the files above isn't validly
signed.

## Notes

- Windows SmartScreen builds a reputation for the signer over time, so the first signed releases may still show a
  warning for a while.
- Tag builds aren't signed: the federated credential covers the `main` branch only, which is where releases are built.
