@IsTest
private class CaseClientNotificationTest {
    @TestSetup
    static void configureAppUrl() {
        insert new Appeals_Dr_Setting__c(
            SetupOwnerId = UserInfo.getOrganizationId(),
            App_Url__c = 'https://app.example.com/'
        );
    }
    private class RecordingSender extends CaseClientNotification.EmailSender {
        private List<Messaging.SingleEmailMessage> sent = new List<Messaging.SingleEmailMessage>();
        private Boolean accepts = true;

        public override List<Boolean> send(List<Messaging.SingleEmailMessage> emails) {
            sent.addAll(emails);
            List<Boolean> results = new List<Boolean>();
            for (Messaging.SingleEmailMessage email : emails) {
                results.add(accepts);
            }
            return results;
        }
    }

    private static Case newCase(Id contactId, String config) {
        return new Case(
            Subject = 'Client notification test',
            Status = 'New',
            Origin = 'Phone',
            ContactId = contactId,
            Case_Onboarding__c = config
        );
    }

    private static Contact testContact() {
        Contact recipient = new Contact(LastName = 'Notification Test', Email = 'notification-test@example.invalid');
        insert recipient;
        return recipient;
    }

    private static void simulateTransition(List<Case> records, String previousStatus, String nextStatus) {
        Map<Id, Case> before = new Map<Id, Case>();
        for (Case record : records) {
            before.put(record.Id, new Case(Id = record.Id, Status = previousStatus));
            record.Status = nextStatus;
        }
        CaseClientNotification.onUpdate(records, before);
    }

    @IsTest
    static void sendsOneEmailAndStampsNewFiles() {
        Contact contact = testContact();
        Case record = newCase(contact.Id, '[{"fieldapiname":"Subject"}]');
        insert record;
        Datetime earlier = System.now().addHours(-1);
        Required_File__c fresh = new Required_File__c(
            Case__c = record.Id, Name = 'Invoice', Short_Description__c = 'Latest invoice'
        );
        Required_File__c prior = new Required_File__c(
            Case__c = record.Id, Name = 'Receipt', Urgent__c = true, Client_Notified_At__c = earlier
        );
        insert new List<Required_File__c>{ fresh, prior };
        RecordingSender recorder = new RecordingSender();
        CaseClientNotification.sender = recorder;

        Test.startTest();
        update new Case(Id = record.Id, Status = 'Waiting on Client');
        update new Case(Id = record.Id, Subject = 'Still waiting');
        simulateTransition(new List<Case>{ record }, 'Waiting on Client', 'In Progress - Tech');
        Test.stopTest();

        System.assertEquals(1, recorder.sent.size());
        Messaging.SingleEmailMessage email = recorder.sent[0];
        System.assertEquals(contact.Id, email.getTargetObjectId());
        String body = email.getPlainTextBody();
        for (String expected : new List<String>{
            'Provide onboarding information', '- Subject',
            'Required files', 'Invoice', 'Latest invoice', 'Open your case:'
        }) {
            System.assert(body.contains(expected), expected);
        }
        System.assert(!body.contains('Receipt'), 'Previously notified files must be excluded.');
        System.assert(body.contains('https://app.example.com/issues/' + record.Id));
        String richBody = email.getHtmlBody();
        System.assert(richBody.contains('email_pulse'));
        System.assert(richBody.contains('email_logo_white'));
        System.assert(richBody.contains('email_grouped_field'));
        System.assert(richBody.contains('email_grouped_files'));
        System.assert(richBody.contains('email_grouped_file'));
        System.assert(richBody.contains('#FFF4E4'));
        System.assert(richBody.contains('#F4F6F9'));
        System.assert(richBody.contains('file-asset-public/email_grouped_field?oid=' + UserInfo.getOrganizationId()));
        System.assert(richBody.contains('href="https://app.example.com/issues/' + record.Id + '"'));
        System.assert(richBody.contains('Invoice'));
        System.assert(!richBody.contains('Receipt'));
        System.assert(!richBody.contains('///issues/'));
        Datetime sentAt = [SELECT Last_Client_Notification__c FROM Case WHERE Id = :record.Id].Last_Client_Notification__c;
        System.assertNotEquals(null, sentAt);
        Map<Id, Required_File__c> files = new Map<Id, Required_File__c>([
            SELECT Client_Notified_At__c FROM Required_File__c WHERE Case__c = :record.Id
        ]);
        System.assertEquals(sentAt, files.get(fresh.Id).Client_Notified_At__c);
        System.assertEquals(earlier, files.get(prior.Id).Client_Notified_At__c);
    }

    @IsTest
    static void skipsEmptyAndMissingContactAndNeverStampsFailure() {
        Contact contact = testContact();
        Case record = newCase(contact.Id, '[]');
        Case missingContact = newCase(null, '[{"fieldapiname":"Subject"}]');
        insert new List<Case>{ record, missingContact };
        RecordingSender recorder = new RecordingSender();
        CaseClientNotification.sender = recorder;

        simulateTransition(new List<Case>{ record, missingContact }, 'New', 'Waiting on Client');
        System.assertEquals(0, recorder.sent.size());

        Required_File__c file = new Required_File__c(Case__c = record.Id, Name = 'Invoice');
        insert file;
        recorder.accepts = false;
        simulateTransition(new List<Case>{ record }, 'New', 'waiting on client');
        System.assertEquals(1, recorder.sent.size());
        System.assert(!recorder.sent[0].getPlainTextBody().contains('Latest message'));
        System.assertEquals(null, [SELECT Client_Notified_At__c FROM Required_File__c WHERE Id = :file.Id].Client_Notified_At__c);
        System.assertEquals(null, [SELECT Last_Client_Notification__c FROM Case WHERE Id = :record.Id].Last_Client_Notification__c);
    }

    @IsTest
    static void handlesBulkAndInvalidOnboarding() {
        Contact contact = testContact();
        List<Case> records = new List<Case>();
        for (Integer i = 0; i < 200; i++) {
            records.add(newCase(contact.Id, '[{"fieldapiname":"Subject"}]'));
        }
        insert records;
        RecordingSender recorder = new RecordingSender();
        CaseClientNotification.sender = recorder;
        Test.startTest();
        simulateTransition(records, 'New', 'Waiting on Client');
        Test.stopTest();
        System.assertEquals(200, recorder.sent.size());
        System.assertEquals(false, CaseClientNotification.needsOnboarding(new Case(Case_Onboarding__c = 'invalid')));
        System.assertEquals(false, CaseClientNotification.needsOnboarding(
            new Case(Case_Onboarding__c = '[{"fieldapiname":"Subject"}]', Onboarding_Info_Provided__c = true)
        ));
        System.assertEquals(false, CaseClientNotification.needsOnboarding(
            new Case(Case_Onboarding__c = '[null,{"fieldapiname":"Invalid Field"}]')
        ));
    }

    @IsTest
    static void includesOnlyNewTeamMessage() {
        Id messageId = (Id) (Case_Message__c.SObjectType.getDescribe().getKeyPrefix() + '000000000001');
        Case_Message__c latest = new Case_Message__c(
            Id = messageId, Sender_Type__c = 'Internal', Message_Body__c = '<p>Please confirm.</p>'
        );
        Case record = newCase(null, '[{"fieldapiname":"Subject"}]');
        Required_File__c file = new Required_File__c(Name = 'Invoice');
        CaseClientNotification.Notice notice = new CaseClientNotification.Notice(
            record, latest, new List<Required_File__c>{ file }
        );
        System.assertEquals(3, notice.sections.size());
        System.assert(notice.sections[0].contains('Subject'));
        System.assertEquals(messageId, notice.messageId);
        System.assertEquals('Latest message\nPlease confirm.', notice.sections[1]);
        System.assert(notice.htmlSections[1].contains('email_grouped_message'));

        latest.Client_Notified_At__c = System.now();
        System.assertEquals(null, new CaseClientNotification.Notice(record, latest, null).messageId);
        Required_File__c alreadySent = new Required_File__c(Name = 'Previously sent', Client_Notified_At__c = System.now());
        System.assertEquals(1, new CaseClientNotification.Notice(
            record, latest, new List<Required_File__c>{ alreadySent }
        ).sections.size(), 'Already sent files must not create a Required files section.');
        System.assertEquals(new List<String>{ 'ASIN', 'Subject' }, CaseClientNotification.onboardingFieldLabels(
            new Case(Case_Onboarding__c = '[{"fieldapiname":"ASIN__c","fieldlabel":"ASIN"},' +
                '{"fieldapiname":"Subject","fieldlabel":""},{"fieldapiname":"ASIN__c"}]')
        ));
        latest.Client_Notified_At__c = null;
        latest.Sender_Type__c = 'External';
        System.assertEquals(null, new CaseClientNotification.Notice(record, latest, null).messageId);
    }

    @IsTest
    static void usesOneEmailInvocationPerBatch() {
        Contact recipient = testContact();
        List<Messaging.SingleEmailMessage> emails = new List<Messaging.SingleEmailMessage>();
        for (Integer i = 0; i < 101; i++) {
            Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
            email.setTargetObjectId(recipient.Id);
            email.setSaveAsActivity(false);
            email.setSubject('Synthetic notification test');
            email.setPlainTextBody('Synthetic notification test');
            emails.add(email);
        }
        Boolean hasSender = [
            SELECT COUNT() FROM OrgWideEmailAddress WHERE DisplayName IN ('Appeals Doctor', 'Appeals Dr Team')
        ] > 0;

        Test.startTest();
        List<Boolean> results = new CaseClientNotification.EmailSender().send(emails);
        System.assertEquals(hasSender ? 2 : 0, Limits.getEmailInvocations());
        Test.stopTest();
        System.assertEquals(hasSender ? emails.size() : 0, results.size());
    }
}
