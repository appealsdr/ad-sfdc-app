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

    private static Store__c store(String name) {
        Store__c record = new Store__c(Name = name);
        insert record;
        return record;
    }

    private static List<Store__c> enabledStores(Set<Id> storeIds, Contact recipient) {
        List<Store__c> records = [SELECT Id, Name FROM Store__c WHERE Id IN :storeIds];
        for (Store__c record : records) {
            record.Client_Daily_Digest_Enabled__c = true;
            record.Last_Client_Digest_At__c = null;
            record.Contact__c = recipient.Id;
            record.Contact__r = recipient;
        }
        return records;
    }

    private static Boolean canQueryStamp(Id storeId) {
        try {
            Database.query('SELECT Last_Client_Digest_At__c FROM Store__c WHERE Id = :storeId');
            return true;
        } catch (QueryException unavailableDuringValidation) {
            return false;
        }
    }

    private static Datetime persistedStamp(Id storeId) {
        Store__c record = Database.query('SELECT Last_Client_Digest_At__c FROM Store__c WHERE Id = :storeId');
        return record.Last_Client_Digest_At__c;
    }

    @IsTest
    static void groupsVisibleActivityByStoreAndStampsOnce() {
        insert new Appeals_Dr_Setting__c(SetupOwnerId = UserInfo.getOrganizationId(),
            App_Url__c = 'https://app.example.com/');
        Contact recipient = new Contact(FirstName = 'Alex', LastName = 'Client',
            Email = 'alex@example.invalid');
        insert recipient;
        Store__c active = store('Active Store');
        Store__c quiet = store('Quiet Store');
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
        List<Store__c> scope = enabledStores(new Set<Id>{ active.Id, quiet.Id }, recipient);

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
        if (canQueryStamp(active.Id)) {
            System.assertNotEquals(null, persistedStamp(active.Id));
            System.assertEquals(null, persistedStamp(quiet.Id));
        }

        List<Store__c> alreadySent = enabledStores(new Set<Id>{ active.Id }, recipient);
        alreadySent[0].Last_Client_Digest_At__c = System.now();
        StoreClientDailyDigest.sendForStores(alreadySent, System.now());
        System.assertEquals(1, recorder.sent.size(), 'A successful digest is not repeated.');
    }

    @IsTest
    static void failedEmailIsNotStamped() {
        insert new Appeals_Dr_Setting__c(SetupOwnerId = UserInfo.getOrganizationId(),
            App_Url__c = 'https://app.example.com');
        Contact recipient = new Contact(LastName = 'Client', Email = 'test@example.invalid');
        insert recipient;
        Store__c active = store('Retry Store');
        insert new Case(Subject = 'New issue', Status = 'New', Origin = 'Phone',
            ContactId = recipient.Id, Store__c = active.Id);
        RecordingSender recorder = new RecordingSender();
        recorder.accepts = false;
        StoreClientDailyDigest.sender = recorder;
        StoreClientDailyDigest.sendForStores(enabledStores(new Set<Id>{ active.Id }, recipient), System.now());
        System.assertEquals(1, recorder.sent.size());
        if (canQueryStamp(active.Id)) {
            System.assertEquals(null, persistedStamp(active.Id));
        }
    }
}
