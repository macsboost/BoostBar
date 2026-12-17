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

## Tell the workflow

The account's details are in the `env:` block of `.github/workflows/windows.yml` (none of them are secret). Once the
certificate profile exists, put its name in `SIGNING_PROFILE` there; the next build of `main` signs. Its "Check the
signatures" step fails the build if any of the files above isn't validly signed.

The account set up for BoostBar: Artifact Signing account `boostbar-signing` (Basic, East US) in resource group
`boostbar-signing`; certificate profile `boostbar-public` (Public Trust, publisher "macsboost incorporated", identity
validated through 3/17/2029); app registration "BoostBar GitHub signing" holding the Certificate Profile Signer role on
the account, with federated credentials (issuer `https://token.actions.githubusercontent.com`, audience
`api://AzureADTokenExchange`) for both forms of the subject GitHub sends for `main`:
`repo:macsboost/BoostBar:ref:refs/heads/main` and, with the account and repository IDs,
`repo:macsboost@1008516/BoostBar@1466522948:ref:refs/heads/main`. GitHub sends the second form today; without a
credential for it, "Sign in to Azure" fails with AADSTS700213. Add it with the "Other issuer" scenario: the GitHub
Actions scenario in the portal only writes the first form.

First signed build: run 49954357077 (Dec 16, 2026), all eight files Valid and signed by macsboost incorporated.

## Notes

- Windows SmartScreen builds a reputation for the signer over time, so the first signed releases may still show a
  warning for a while.
- Tag builds aren't signed: the federated credential covers the `main` branch only, which is where releases are built.
