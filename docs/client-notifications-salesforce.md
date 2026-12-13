# Salesforce client notifications

## Sandbox Flow inventory

The Appeals Doctor partial sandbox had the following active client-email paths before the change.

| Flow | Entry and recipient | Existing email |
| --- | --- | --- |
| `Client_Notification_Case_Message` v2 | After create of a Case-linked internal message with `Internal_Only__c = false`. The recipient subflow preferred the service contract Contact with a Case Contact fallback. | Flow Send Email, `Client_Message_Case`, client link from `Case_Message__c.Case_Link__c`. The action has no explicit sender override. |
| `Client_Notification_Required_File` v2 | After create of a Case- or Store-linked file request. The recipient subflow resolved the Contact by Store/Account, with a Case Contact fallback. | Flow Send Email, `Client_Required_File`, client link from `Required_File__c.Case_Link__c`. The action has no explicit sender override. |
| `Case_Message_After_Create_Send_Email` v6 | After create of a Case-linked message. Internal messages went to the Case Contact and client replies went to the Case owner. | Flow Send Email, `New_Message_Cleint` and `New_Message_Tech`. |

The new versions gate Case-linked client sends on urgency at creation or promotion, an open Case, and a blank notification timestamp. To implement the specified primary recipient for Case notifications, the Case branches now use the primary Case Contact. The existing templates, sender settings, and link merges are reused. The Store-only required-file branch still resolves its recipient through the original subflow. The legacy message Flow keeps its Case-owner path for client replies, closing the duplicate client-email route. `Internal_Only__c` still protects staff-only content.

## Combined email

The Apex trigger detects the Case status transition and queries the applicable sections in bulk. Apex lets the service compose one message per Case, inspect individual email results, and stamp only successful sends while handling a bulk update. Previously notified outstanding files can still be listed with their original timestamps. The combined email now uses the logo, pulse image, colors, button, and footer pattern from the existing client templates, with a plain-text alternative.

The sandbox Case describe found no onboarding date field. The onboarding section requires `Onboarding_Info_Provided__c = false` and at least one valid `fieldapiname` entry in the `Case_Onboarding__c` JSON array, matching the app's `parseOnboardingConfig` check. The combined email builds its client-app button from the configured `Appeals_Dr_Setting__c.App_Url__c` and the app's `/issues/{caseId}` route. This route resolves the Store from the Case, so the link also works for Cases whose Store lacks `appealsdoctor_vuid__c`. When the app base URL is absent or invalid, the send is skipped and logged. Sender selection prefers `Appeals Doctor` and supports the existing sandbox org-wide display name `Appeals Dr Team`.

## Release and verification

Deploy the Salesforce metadata before the web app release. Verify that the target org has the existing Flow templates, recipient subflow, and dependencies, including `Case_Link__c`, `Internal_Only__c`, and the two onboarding fields. Assign `Client_Notification_Fields` to the JWT integration user. Reconcile any target-org layout or Flow differences against the currently active metadata before deployment.

Sandbox Deliverability was set to **System email only** before deployment. This allows verification of save behavior and timestamp suppression, plus Apex tests for composition and successful-send timestamping with a test sender. Verify live arrival, urgent-success timestamping, and the final combined email with an owned test mailbox and an approved isolated delivery setup. Keep real client Contacts out of verification.

- Active sandbox versions are Case message v3, required file v3, and legacy Case message v7. The app integration user's field permission assignment was verified.
- Apex run `707VZ0000HFjsgv` passed all five tests, with 93% coverage for the service and 100% for the trigger. The suite covers a 200-Case batch, the three-section composition, empty and missing-recipient cases, and timestamp updates on accepted sends.
- The synthetic sandbox smoke test confirmed routine and urgent record saves, required-file urgency promotion, and Case status changes under blocked delivery. All notification timestamps stayed blank. The test records were rolled back. An existing message-trigger dependency failed during isolated Apex test inserts, so the suite tests the message section with in-memory records. Case Message DML succeeded in the sandbox smoke test.

The web app changes are tracked in [Client notifications in the web app](client-notifications-app-follow-up.md).
