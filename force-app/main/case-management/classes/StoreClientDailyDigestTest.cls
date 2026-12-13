@IsTest
private class StoreClientDailyDigestTest {
    private class RecordingSender extends CaseClientNotification.EmailSender {
        List<Messaging.SingleEmailMessage> sent = new List<Messaging.SingleEmailMessage>();
        Boolean accepts = true;

        public override List<Boolean> send(List<Messaging.SingleEmailMessage> emails) {
            sent.addAll(emails);
            List<Boolean> results = new List<Boolean>();
            for (Messaging.SingleEmailMessage email : emails) results.add(accepts);
            return results;
        }
    }

    private static Store__c store(String name, Id contactId) {
        Store__c record = new Store__c(Name = name, Contact__c = contactId,
            Client_Daily_Digest_Enabled__c = true);
        insert record;
        return record;
    }

    @IsTest
    static void groupsVisibleActivityByStoreAndStampsOnce() {
        insert new Appeals_Dr_Setting__c(SetupOwnerId = UserInfo.getOrganizationId(),
            App_Url__c = 'https://app.example.com/');
        Contact recipient = new Contact(FirstName = 'Alex', LastName = 'Client',
            Email = 'alex@example.invalid');
        insert recipient;
        Store__c active = store('Active Store', recipient.Id);
        Store__c quiet = store('Quiet Store', recipient.Id);
        Case first = new Case(Subject = 'First issue', Status = 'New', Origin = 'Phone',
            ContactId = recipient.Id, Store__c = active.Id);
        Case second = new Case(Subject = 'Second issue', Status = 'New', Origin = 'Phone',
            ContactId = recipient.Id, Store__c = active.Id);
        Case untouched = new Case(Subject = 'Unchanged issue', Status = 'New', Origin = 'Phone',
            ContactId = recipient.Id, Store__c = quiet.Id);
        insert new List<Case>{ first, second, untouched };
        Datetime twoDaysAgo = System.now().addDays(-2);
        Test.setCreatedDate(first.Id, twoDaysAgo);
        Test.setCreatedDate(second.Id, twoDaysAgo);
        Test.setCreatedDate(untouched.Id, twoDaysAgo);
        insert new List<Case_Message__c>{
            new Case_Message__c(Case__c = first.Id, Sender_Type__c = 'Internal',
                Sender_User__c = UserInfo.getUserId(), Internal_Only__c = false,
                Message_Body__c = 'We submitted the appeal.'),
            new Case_Message__c(Case__c = first.Id, Sender_Type__c = 'Internal',
                Sender_User__c = UserInfo.getUserId(), Internal_Only__c = true,
                Message_Body__c = 'Private legal notes'),
            new Case_Message__c(Case__c = first.Id, Sender_Type__c = 'External',
                Sender_Contact__c = recipient.Id, Internal_Only__c = false,
                Message_Body__c = 'Client sent an update.'),
            new Case_Message__c(Case__c = untouched.Id, Sender_Type__c = 'Internal',
                Sender_User__c = UserInfo.getUserId(), Internal_Only__c = true,
                Message_Body__c = 'Private quiet note')
        };
        insert new Required_File__c(Case__c = second.Id, Name = 'Invoice');
        RecordingSender recorder = new RecordingSender();
        StoreClientDailyDigest.sender = recorder;
        List<Store__c> scope = [SELECT Id, Name, Contact__c, Contact__r.Email,
            Contact__r.FirstName, Client_Daily_Digest_Enabled__c, Last_Client_Digest_At__c
            FROM Store__c WHERE Id IN :new Set<Id>{ active.Id, quiet.Id }];

        Test.startTest();
        StoreClientDailyDigest.sendForStores(scope, System.now());
        Test.stopTest();

        System.assertEquals(1, recorder.sent.size(), 'Only the active Store gets a digest.');
        Messaging.SingleEmailMessage email = recorder.sent[0];
        System.assertEquals(recipient.Id, email.getTargetObjectId());
        String body = email.getPlainTextBody();
        System.assert(body.contains('We submitted the appeal.'));
        System.assert(body.contains('Client message: Client sent an update.'));
        System.assert(body.contains('File requested: Invoice'));
        System.assert(body.contains('https://app.example.com/issues/' + first.Id));
        System.assert(body.contains('https://app.example.com/issues/' + second.Id));
        System.assert(!body.contains('Private legal notes'));
        System.assert(!body.contains('Private quiet note'));
        System.assert(email.getHtmlBody().contains('email_pulse'));
        Store__c sent = [SELECT Last_Client_Digest_At__c FROM Store__c WHERE Id = :active.Id];
        System.assertNotEquals(null, sent.Last_Client_Digest_At__c);
        System.assertEquals(null, [SELECT Last_Client_Digest_At__c FROM Store__c WHERE Id = :quiet.Id].Last_Client_Digest_At__c);

        StoreClientDailyDigest.sendForStores([SELECT Id, Name, Contact__c, Contact__r.Email,
            Contact__r.FirstName, Client_Daily_Digest_Enabled__c, Last_Client_Digest_At__c
            FROM Store__c WHERE Id = :active.Id], System.now());
        System.assertEquals(1, recorder.sent.size(), 'A successful digest is not repeated.');
    }

    @IsTest
    static void failedEmailIsNotStamped() {
        insert new Appeals_Dr_Setting__c(SetupOwnerId = UserInfo.getOrganizationId(),
            App_Url__c = 'https://app.example.com');
        Contact recipient = new Contact(LastName = 'Client', Email = 'test@example.invalid');
        insert recipient;
        Store__c active = store('Retry Store', recipient.Id);
        insert new Case(Subject = 'New issue', Status = 'New', Origin = 'Phone',
            ContactId = recipient.Id, Store__c = active.Id);
        RecordingSender recorder = new RecordingSender();
        recorder.accepts = false;
        StoreClientDailyDigest.sender = recorder;
        StoreClientDailyDigest.sendForStores([SELECT Id, Name, Contact__c, Contact__r.Email,
            Contact__r.FirstName, Client_Daily_Digest_Enabled__c, Last_Client_Digest_At__c
            FROM Store__c WHERE Id = :active.Id], System.now());
        System.assertEquals(1, recorder.sent.size());
        System.assertEquals(null, [SELECT Last_Client_Digest_At__c FROM Store__c
            WHERE Id = :active.Id].Last_Client_Digest_At__c);
    }
}
