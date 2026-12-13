# Client notifications in the web app

Implement this as a separate PR from `staging` in `ad-saas-web-app`. Salesforce owns notification eligibility, email delivery, and timestamps. The web app reads Salesforce fields and displays urgency.

| App area | Change |
| --- | --- |
| `src/lib/types/app-message.ts` | Add `urgent: boolean` and `clientNotifiedAt: string \| null` to `AppMessage`. |
| `src/lib/server/salesforce/app-messages.ts` | Select `Urgent__c` and `Client_Notified_At__c` and map them in `mapAppMessageRow`. Retry with the previous projection on `INVALID_FIELD` for the added fields, returning `false` and `null` for missing values. Keep the client-message create payload unchanged. |
| `src/lib/server/salesforce/required-files.ts` | Add `urgent: boolean` to `RequiredFile` and map `Urgent__c`. Apply the missing-field fallback to both single-parent and batch queries that share the field list. |
| `src/lib/components/messages/ConversationPanel.svelte` | Display a small **Urgent** badge for urgent Case messages. |
| `src/lib/components/cases/CaseWorkspace.svelte` | Display the same badge on urgent files in the case's required-file UI. Apply it in the shared renderer through a case-only option if that renderer is also used by store pages. |

Update the fixture builders in `tests/messages/` and `tests/unit/required-file-upload.test.ts`. Test true and false urgency, message timestamp and null mapping, and the legacy SOQL retry for messages and for both required-file query paths. Confirm real query errors still propagate and client-created messages omit urgency and notification timestamps.

Run `npm run check`, `npm test`, and `npm run lint` in the web app. Verify both badges on sandbox data and test the fallback with a mocked org response missing the new fields. Coordinate release so the Salesforce admin deploys the metadata and assigns the field permission set before the app release.

## Daily digest and Case shortcuts

The daily digest sends from Salesforce and uses the existing `/issues/{caseId}` route. No app change is required to generate or schedule it. If Store managers should control delivery in the web app, add a Store setting for `Client_Daily_Digest_Enabled__c`, show the primary `Contact__c` recipient and `Last_Client_Digest_At__c`, and restrict edits to authorized staff. Keep the default off until recipient data is reviewed. The Amazon and Seller Central formula links are for technicians in Salesforce; they do not require an app change.
