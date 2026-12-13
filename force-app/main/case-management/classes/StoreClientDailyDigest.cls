public without sharing class StoreClientDailyDigest implements Database.Batchable<SObject>, Schedulable {
    private static final String LOG_NAME = 'StoreClientDailyDigest';
    private static final String ASSETS = 'https://appealsdoctor.file.force.com/file-asset-public/';
    private static final String ASSET_ORG = '?oid=00DKd00000BeVAC';

    @TestVisible private static CaseClientNotification.EmailSender sender = new CaseClientNotification.EmailSender();

    public void execute(SchedulableContext context) {
        Database.executeBatch(new StoreClientDailyDigest(), 1);
    }

    public Database.QueryLocator start(Database.BatchableContext context) {
        return Database.getQueryLocator([
            SELECT Id, Name, Contact__c, Contact__r.Email, Contact__r.FirstName,
                Last_Client_Digest_At__c
            FROM Store__c
            WHERE Client_Daily_Digest_Enabled__c = true AND Contact__c != null
        ]);
    }

    public void execute(Database.BatchableContext context, List<SObject> scope) {
        List<Store__c> stores = new List<Store__c>();
        for (SObject item : scope) stores.add((Store__c) item);
        sendForStores(stores, System.now());
    }

    public void finish(Database.BatchableContext context) {}

    @TestVisible
    private static void sendForStores(List<Store__c> stores, Datetime now) {
        // The scheduler runs in an Eastern user context, including daylight saving changes.
        Datetime since = Datetime.newInstance(now.date().addDays(-1), Time.newInstance(18, 0, 0, 0));
        Map<Id, Store__c> eligible = new Map<Id, Store__c>();
        for (Store__c store : stores) {
            if (store.Client_Daily_Digest_Enabled__c && store.Contact__c != null &&
                store.Contact__r != null && !String.isBlank(store.Contact__r.Email) &&
                (store.Last_Client_Digest_At__c == null ||
                    store.Last_Client_Digest_At__c.date() != now.date())) {
                eligible.put(store.Id, store);
            }
        }
        if (eligible.isEmpty()) return;

        String appBase = appBase();
        if (appBase == null) {
            System.debug(LoggingLevel.WARN, LOG_NAME + ': App URL is not configured.');
            return;
        }

        Map<Id, Case> casesById = new Map<Id, Case>([
            SELECT Id, Store__c, CaseNumber, Subject, Status, IsClosed, CreatedDate
            FROM Case WHERE Store__c IN :eligible.keySet()
            ORDER BY CreatedDate DESC
        ]);
        if (casesById.isEmpty()) return;
        Map<Id, List<String>> activity = new Map<Id, List<String>>();
        for (Case record : casesById.values()) {
            if (record.CreatedDate >= since && record.CreatedDate <= now) {
                add(activity, record.Id, 'Case opened');
            }
        }
        for (CaseHistory change : [
            SELECT CaseId, NewValue FROM CaseHistory
            WHERE CaseId IN :casesById.keySet() AND Field = 'Status'
                AND CreatedDate >= :since AND CreatedDate <= :now
            ORDER BY CreatedDate ASC
        ]) {
            add(activity, change.CaseId, 'Status changed to ' + String.valueOf(change.NewValue));
        }
        for (Case_Message__c message : [
            SELECT Case__c, Sender_Type__c, Message_Body__c FROM Case_Message__c
            WHERE Case__c IN :casesById.keySet() AND Sender_Type__c IN ('Internal', 'External')
                AND Internal_Only__c = false AND CreatedDate >= :since AND CreatedDate <= :now
            ORDER BY CreatedDate ASC
        ]) {
            if (!String.isBlank(message.Message_Body__c)) {
                add(activity, message.Case__c,
                    (message.Sender_Type__c == 'Internal' ? 'Team message: ' : 'Client message: ') +
                    excerpt(message.Message_Body__c));
            }
        }
        for (Case_Comment__c comment : [
            SELECT Case__c, Comment__c FROM Case_Comment__c
            WHERE Case__c IN :casesById.keySet() AND Internal_Comment__c = false
                AND Incoming__c = false AND CreatedDate >= :since AND CreatedDate <= :now
            ORDER BY CreatedDate ASC
        ]) {
            if (!String.isBlank(comment.Comment__c)) {
                add(activity, comment.Case__c, 'Progress update: ' + excerpt(comment.Comment__c));
            }
        }
        for (Required_File__c file : [
            SELECT Case__c, Name FROM Required_File__c
            WHERE Case__c IN :casesById.keySet() AND CreatedDate >= :since
                AND CreatedDate <= :now AND File_Uploaded__c = false
            ORDER BY CreatedDate ASC
        ]) {
            add(activity, file.Case__c, 'File requested: ' + file.Name);
        }
        for (Case_File__c file : [
            SELECT Case__c, File_Name__c, Document_Type__c FROM Case_File__c
            WHERE Case__c IN :casesById.keySet() AND Client_Response_Date_Time__c >= :since
                AND Client_Response_Date_Time__c <= :now
            ORDER BY Client_Response_Date_Time__c ASC
        ]) {
            String fileName = String.isBlank(file.File_Name__c) ? file.Document_Type__c : file.File_Name__c;
            add(activity, file.Case__c, 'File received' +
                (String.isBlank(fileName) ? '' : ': ' + fileName));
        }

        Map<Id, List<Case>> changed = new Map<Id, List<Case>>();
        Map<Id, List<Case>> otherOpen = new Map<Id, List<Case>>();
        for (Case record : casesById.values()) {
            if (activity.containsKey(record.Id)) {
                if (!changed.containsKey(record.Store__c)) changed.put(record.Store__c, new List<Case>());
                changed.get(record.Store__c).add(record);
            } else if (!record.IsClosed) {
                if (!otherOpen.containsKey(record.Store__c)) otherOpen.put(record.Store__c, new List<Case>());
                otherOpen.get(record.Store__c).add(record);
            }
        }

        List<Messaging.SingleEmailMessage> emails = new List<Messaging.SingleEmailMessage>();
        List<Id> storeIds = new List<Id>();
        for (Store__c store : eligible.values()) {
            if (!changed.containsKey(store.Id)) continue;
            emails.add(buildEmail(store, changed.get(store.Id), otherOpen.get(store.Id), activity, appBase, now));
            storeIds.add(store.Id);
        }
        if (emails.isEmpty()) return;
        List<Boolean> results = sender.send(emails);
        List<Store__c> stamps = new List<Store__c>();
        for (Integer index = 0; index < storeIds.size(); index++) {
            if (index < results.size() && results[index]) {
                stamps.add(new Store__c(Id = storeIds[index], Last_Client_Digest_At__c = now));
            }
        }
        if (!stamps.isEmpty()) {
            for (Database.SaveResult result : Database.update(stamps, false)) {
                if (!result.isSuccess()) {
                    System.debug(LoggingLevel.ERROR, LOG_NAME + ': timestamp update failed: ' +
                        result.getErrors()[0].getStatusCode());
                }
            }
        }
    }

    private static Messaging.SingleEmailMessage buildEmail(Store__c store, List<Case> changed,
        List<Case> otherOpen, Map<Id, List<String>> activity, String appBase, Datetime now) {
        List<String> plain = new List<String>();
        List<String> cards = new List<String>();
        Integer resolved = 0;
        for (Case record : changed) {
            if (record.IsClosed) resolved++;
            String link = appBase + '/issues/' + record.Id;
            List<String> lines = new List<String>();
            for (String item : activity.get(record.Id)) {
                lines.add('<li style="margin:0 0 6px;">' + html(item) + '</li>');
            }
            String title = 'Case ' + record.CaseNumber +
                (String.isBlank(record.Subject) ? '' : ' — ' + record.Subject);
            plain.add(title + ' (' + record.Status + ')\n- ' + String.join(activity.get(record.Id), '\n- ') +
                '\n' + link);
            cards.add('<tr><td style="padding:18px 20px;border:1px solid #DCE3EC;border-radius:7px;' +
                'background:#F4F6F9;font-family:Arial,Helvetica,sans-serif;color:#26303D;">' +
                '<strong style="color:#102542;font-size:17px;">' + html(title) + '</strong>' +
                '<div style="color:#667085;margin:5px 0 10px;">Current status: ' + html(record.Status) +
                '</div><ul style="padding-left:19px;margin:0 0 10px;">' + String.join(lines, '') +
                '</ul><a href="' + html(link) + '" style="color:#B56A00;font-weight:bold;">Open case</a>' +
                '</td></tr><tr><td height="12"></td></tr>');
        }
        String otherHtml = '';
        if (otherOpen != null && !otherOpen.isEmpty()) {
            List<String> otherLines = new List<String>();
            for (Case record : otherOpen) {
                otherLines.add('<li style="margin:0 0 6px;"><a href="' +
                    html(appBase + '/issues/' + record.Id) + '" style="color:#102542;">Case ' +
                    html(record.CaseNumber) + '</a> — ' + html(record.Status) + '</li>');
                plain.add('Other open case ' + record.CaseNumber + ': ' + record.Status);
            }
            otherHtml = '<h3 style="color:#102542;margin:24px 0 8px;">Other open cases</h3>' +
                '<ul style="padding-left:19px;margin:0;">' + String.join(otherLines, '') + '</ul>';
        }
        Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
        email.setTargetObjectId(store.Contact__c);
        email.setSaveAsActivity(false);
        email.setSubject('Your daily case update — ' + store.Name);
        email.setPlainTextBody('Hello' + (String.isBlank(store.Contact__r.FirstName) ? '' :
            ' ' + store.Contact__r.FirstName) + ',\n\nHere is your update for ' + store.Name +
            '. ' + changed.size() + ' case(s) changed; ' + resolved + ' resolved.\n\n' +
            String.join(plain, '\n\n') + '\n\nThe Appeals Dr team');
        email.setHtmlBody('<html><body style="margin:0;background:#EEF1F5;">' +
            '<table role="presentation" width="100%" bgcolor="#EEF1F5"><tr><td align="center" ' +
            'style="padding:32px 12px;"><table role="presentation" width="600" bgcolor="#FFFFFF" ' +
            'style="width:100%;max-width:600px;"><tr><td style="padding:26px 40px 8px;">' +
            '<img src="' + ASSETS + 'logo' + ASSET_ORG + '" width="150" alt="Appeals Dr"></td></tr>' +
            '<tr><td><img src="' + ASSETS + 'email_pulse' + ASSET_ORG +
            '" width="600" alt="" style="display:block;width:100%;"></td></tr>' +
            '<tr><td style="padding:22px 40px 32px;font:15px/24px Arial,Helvetica,sans-serif;color:#26303D;">' +
            '<h2 style="color:#102542;margin:0 0 12px;">Daily case update</h2>' +
            '<p>Hello' + (String.isBlank(store.Contact__r.FirstName) ? '' :
                ' ' + html(store.Contact__r.FirstName)) + ',</p>' +
            '<p>Here is what happened for <strong>' + html(store.Name) + '</strong> in the past day.</p>' +
            '<table role="presentation" width="100%" style="margin:18px 0;background:#FFF4E4;' +
            'border:1px solid #F7D6A6;"><tr><td style="padding:14px 18px;color:#102542;">' +
            '<strong>' + changed.size() + ' cases updated</strong> &nbsp;·&nbsp; ' + resolved +
            ' resolved</td></tr></table><table role="presentation" width="100%" cellspacing="0">' +
            String.join(cards, '') + '</table>' + otherHtml +
            '<p style="margin:24px 0 0;">Thanks,<br><strong>The Appeals Dr team</strong></p>' +
            '</td></tr><tr><td bgcolor="#102542" style="padding:24px 40px;color:#B9C4D6;' +
            'font:12px/19px Arial,Helvetica,sans-serif;">AD SaaS Inc., doing business as Appeals Dr<br>' +
            '323 NW 4th Ave, Unit 2, Hallandale Beach, FL 33009</td></tr>' +
            '</table></td></tr></table></body></html>');
        return email;
    }

    private static void add(Map<Id, List<String>> activity, Id caseId, String item) {
        if (!activity.containsKey(caseId)) activity.put(caseId, new List<String>());
        activity.get(caseId).add(item);
    }

    private static String excerpt(String value) {
        String plain = value.stripHtmlTags().replaceAll('\\s+', ' ').trim();
        return plain.length() > 350 ? plain.substring(0, 347) + '...' : plain;
    }

    private static String html(String value) { return value == null ? '' : value.escapeHtml4(); }

    private static String appBase() {
        Appeals_Dr_Setting__c settings = Appeals_Dr_Setting__c.getInstance();
        String base = settings == null || String.isBlank(settings.App_Url__c)
            ? null : settings.App_Url__c.trim().replaceAll('/+$', '');
        return !String.isBlank(base) && Pattern.matches('(?i)https://[a-z0-9.-]+(:[0-9]+)?', base)
            ? base : null;
    }
}
