public without sharing class CaseClientNotification {
    private static final String WAITING = 'Waiting on Client';
    private static final String LOG_NAME = 'CaseClientNotification';

    @TestVisible
    private static EmailSender sender = new EmailSender();

    public static void onUpdate(List<Case> records, Map<Id, Case> previous) {
        Set<Id> caseIds = new Set<Id>();
        for (Case record : records) {
            if (WAITING.equalsIgnoreCase(record.Status) &&
                !WAITING.equalsIgnoreCase(previous.get(record.Id).Status)) {
                caseIds.add(record.Id);
            }
        }
        if (!caseIds.isEmpty()) {
            try {
                notifyClients(caseIds);
            } catch (Exception ex) {
                System.debug(LoggingLevel.ERROR, LOG_NAME + ': ' + ex.getTypeName() + ' at line ' + ex.getLineNumber());
            }
        }
    }

    private static void notifyClients(Set<Id> caseIds) {
        Map<Id, List<Required_File__c>> filesByCase = new Map<Id, List<Required_File__c>>();
        for (Required_File__c file : [
            SELECT Id, Case__c, Name, Short_Description__c, Urgent__c, Client_Notified_At__c
            FROM Required_File__c
            WHERE Case__c IN :caseIds AND File_Uploaded__c = false AND Last_Version__c = null
            ORDER BY Case__c, Name, Id
        ]) {
            if (!filesByCase.containsKey(file.Case__c)) {
                filesByCase.put(file.Case__c, new List<Required_File__c>());
            }
            filesByCase.get(file.Case__c).add(file);
        }

        List<Notice> notices = new List<Notice>();
        List<Messaging.SingleEmailMessage> emails = new List<Messaging.SingleEmailMessage>();
        for (Case record : [
            SELECT Id, CaseNumber, Case_Link__c, ContactId, Contact.Email,
                Onboarding_Info_Provided__c, Case_Onboarding__c,
                (SELECT Id, Sender_Type__c, Message_Body__c, Client_Notified_At__c
                 FROM Case_Message__r WHERE Internal_Only__c = false
                 ORDER BY CreatedDate DESC, Id DESC LIMIT 1)
            FROM Case WHERE Id IN :caseIds
        ]) {
            if (record.ContactId == null || String.isBlank(record.Contact.Email)) {
                System.debug(LoggingLevel.WARN, LOG_NAME + ': Case has no Contact email: ' + record.Id);
                continue;
            }
            Case_Message__c latest = record.Case_Message__r.isEmpty() ? null : record.Case_Message__r[0];
            Notice notice = new Notice(record, latest, filesByCase.get(record.Id));
            if (!notice.sections.isEmpty()) {
                notices.add(notice);
                emails.add(notice.toEmail(record));
            }
        }
        if (emails.isEmpty()) {
            return;
        }

        List<Boolean> results = sender.send(emails);
        Datetime sentAt = System.now();
        List<Case> cases = new List<Case>();
        List<Case_Message__c> messages = new List<Case_Message__c>();
        List<Required_File__c> files = new List<Required_File__c>();
        for (Integer i = 0; i < results.size(); i++) {
            Notice notice = notices[i];
            if (!results[i]) {
                System.debug(LoggingLevel.WARN, LOG_NAME + ': Email failed for Case ' + notice.caseId);
                continue;
            }
            cases.add(new Case(Id = notice.caseId, Last_Client_Notification__c = sentAt));
            if (notice.messageId != null) {
                messages.add(new Case_Message__c(Id = notice.messageId, Client_Notified_At__c = sentAt));
            }
            for (Id fileId : notice.unnotifiedFileIds) {
                files.add(new Required_File__c(Id = fileId, Client_Notified_At__c = sentAt));
            }
        }
        if (!messages.isEmpty()) {
            logStampFailures(Database.update(messages, false));
        }
        if (!files.isEmpty()) {
            logStampFailures(Database.update(files, false));
        }
        if (!cases.isEmpty()) {
            logStampFailures(Database.update(cases, false));
        }
    }

    private static void logStampFailures(List<Database.SaveResult> results) {
        for (Database.SaveResult result : results) {
            if (!result.isSuccess()) {
                System.debug(LoggingLevel.ERROR, LOG_NAME + ': Timestamp update failed: ' + result.getErrors()[0].getStatusCode());
            }
        }
    }

    @TestVisible
    private static Boolean needsOnboarding(Case record) {
        if (record.Onboarding_Info_Provided__c || String.isBlank(record.Case_Onboarding__c)) {
            return false;
        }
        try {
            Object config = JSON.deserializeUntyped(record.Case_Onboarding__c);
            if (!(config instanceof List<Object>)) {
                return false;
            }
            for (Object entry : (List<Object>) config) {
                if (entry instanceof Map<String, Object>) {
                    Object apiName = ((Map<String, Object>) entry).get('fieldapiname');
                    if (apiName instanceof String &&
                        Pattern.matches('^[A-Za-z][A-Za-z0-9_]*$', ((String) apiName).trim())) {
                        return true;
                    }
                }
            }
            return false;
        } catch (JSONException ex) {
            return false;
        }
    }

    @TestVisible
    private class Notice {
        private Id caseId;
        @TestVisible
        private Id messageId;
        private List<Id> unnotifiedFileIds = new List<Id>();
        @TestVisible
        private List<String> sections = new List<String>();

        @TestVisible
        private Notice(Case record, Case_Message__c latest, List<Required_File__c> files) {
            caseId = record.Id;
            if (needsOnboarding(record)) {
                sections.add('Provide onboarding information\nPlease complete the onboarding information for your case.');
            }
            if (latest != null && 'Internal'.equalsIgnoreCase(latest.Sender_Type__c) &&
                latest.Client_Notified_At__c == null && !String.isBlank(latest.Message_Body__c)) {
                messageId = latest.Id;
                sections.add('Latest message\n' + latest.Message_Body__c.stripHtmlTags());
            }
            if (files != null && !files.isEmpty()) {
                List<String> lines = new List<String>{ 'Required files' };
                for (Required_File__c file : files) {
                    String line = '- ' + file.Name + (file.Urgent__c ? ' (Urgent)' : '');
                    if (!String.isBlank(file.Short_Description__c)) {
                        line += ' — ' + file.Short_Description__c.stripHtmlTags();
                    }
                    lines.add(line);
                    if (file.Client_Notified_At__c == null) {
                        unnotifiedFileIds.add(file.Id);
                    }
                }
                sections.add(String.join(lines, '\n'));
            }
        }

        private Messaging.SingleEmailMessage toEmail(Case record) {
            Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
            email.setTargetObjectId(record.ContactId);
            email.setSaveAsActivity(false);
            email.setSubject('Action needed on case ' + record.CaseNumber);
            email.setPlainTextBody(String.join(sections, '\n\n') + '\n\nOpen your case: ' + record.Case_Link__c);
            return email;
        }
    }

    public virtual class EmailSender {
        public virtual List<Boolean> send(List<Messaging.SingleEmailMessage> emails) {
            List<OrgWideEmailAddress> addresses = [
                SELECT Id, DisplayName FROM OrgWideEmailAddress
                WHERE DisplayName IN ('Appeals Doctor', 'Appeals Dr Team')
                ORDER BY DisplayName DESC LIMIT 1
            ];
            if (addresses.isEmpty()) {
                System.debug(LoggingLevel.ERROR, LOG_NAME + ': Appeals Doctor org-wide email address is missing.');
                return new List<Boolean>();
            }
            for (Messaging.SingleEmailMessage email : emails) {
                email.setOrgWideEmailAddressId(addresses[0].Id);
            }
            List<Boolean> successes = new List<Boolean>();
            List<Messaging.SingleEmailMessage> batch = new List<Messaging.SingleEmailMessage>();
            for (Integer i = 0; i < emails.size(); i++) {
                batch.add(emails[i]);
                if (batch.size() == 100 || i == emails.size() - 1) {
                    if (Limits.getEmailInvocations() == Limits.getLimitEmailInvocations()) {
                        System.debug(LoggingLevel.ERROR, LOG_NAME + ': Email invocation limit reached.');
                        break;
                    }
                    try {
                        for (Messaging.SendEmailResult result : Messaging.sendEmail(batch, false)) {
                            successes.add(result.isSuccess());
                        }
                    } catch (EmailException ex) {
                        System.debug(LoggingLevel.ERROR, LOG_NAME + ': Email batch failed at line ' + ex.getLineNumber());
                        for (Messaging.SingleEmailMessage email : batch) {
                            successes.add(false);
                        }
                    }
                    batch.clear();
                }
            }
            return successes;
        }
    }
}
