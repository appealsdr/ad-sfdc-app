public without sharing class CaseClientNotification {
    private static final String WAITING = 'Waiting on Client';
    private static final String LOG_NAME = 'CaseClientNotification';
    private static final String ASSETS = 'https://appealsdoctor.file.force.com/file-asset-public/';
    private static final String ASSET_ORG = '?oid=00DKd00000BeVAC';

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
                AND Client_Notified_At__c = null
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
            SELECT Id, CaseNumber, ContactId, Contact.Email, Contact.FirstName,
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
            String appLink = appCaseLink(record.Id);
            if (appLink == null) {
                System.debug(LoggingLevel.WARN, LOG_NAME + ': Case app link is not configured: ' + record.Id);
                continue;
            }
            Case_Message__c latest = record.Case_Message__r.isEmpty() ? null : record.Case_Message__r[0];
            Notice notice = new Notice(record, latest, filesByCase.get(record.Id));
            if (!notice.sections.isEmpty()) {
                notices.add(notice);
                emails.add(notice.toEmail(record, appLink));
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
        return !onboardingFieldLabels(record).isEmpty();
    }

    @TestVisible
    private static List<String> onboardingFieldLabels(Case record) {
        List<String> labels = new List<String>();
        if (record.Onboarding_Info_Provided__c || String.isBlank(record.Case_Onboarding__c)) {
            return labels;
        }
        try {
            Object config = JSON.deserializeUntyped(record.Case_Onboarding__c);
            if (!(config instanceof List<Object>)) {
                return labels;
            }
            Map<String, Schema.SObjectField> caseFields = Case.SObjectType.getDescribe().fields.getMap();
            Set<String> seen = new Set<String>();
            for (Object entry : (List<Object>) config) {
                if (entry instanceof Map<String, Object>) {
                    Map<String, Object> item = (Map<String, Object>) entry;
                    Object apiName = item.get('fieldapiname');
                    if (apiName instanceof String &&
                        Pattern.matches('^[A-Za-z][A-Za-z0-9_]*$', ((String) apiName).trim())) {
                        String fieldName = ((String) apiName).trim();
                        if (!caseFields.containsKey(fieldName) || seen.contains(fieldName)) {
                            continue;
                        }
                        seen.add(fieldName);
                        Object configuredLabel = item.get('fieldlabel');
                        String label = configuredLabel instanceof String ? ((String) configuredLabel).trim() : '';
                        labels.add(String.isBlank(label)
                            ? caseFields.get(fieldName).getDescribe().getLabel() : label);
                    }
                }
            }
            return labels;
        } catch (JSONException ex) {
            return labels;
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
        private List<String> htmlSections = new List<String>();

        @TestVisible
        private Notice(Case record, Case_Message__c latest, List<Required_File__c> files) {
            caseId = record.Id;
            List<String> onboardingFields = onboardingFieldLabels(record);
            if (!onboardingFields.isEmpty()) {
                List<String> lines = new List<String>{ 'Provide onboarding information',
                    'Please complete these fields for your case:' };
                List<String> htmlFields = new List<String>();
                for (String label : onboardingFields) {
                    lines.add('- ' + label);
                    htmlFields.add('<tr><td bgcolor="#FFFFFF" style="padding:10px 13px;' +
                        'border-bottom:5px solid #FFF4E4;font-weight:bold;color:#102542;">' +
                        html(label) + '</td></tr>');
                }
                sections.add(String.join(lines, '\n'));
                htmlSections.add(section('Provide onboarding information', 'email_grouped_field',
                    '#FFF4E4', '#F7D6A6',
                    '<p style="margin:0 0 10px;">Please complete these fields for your case:</p>' +
                    '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0">' +
                    String.join(htmlFields, '') + '</table>'));
            }
            if (latest != null && 'Internal'.equalsIgnoreCase(latest.Sender_Type__c) &&
                latest.Client_Notified_At__c == null && !String.isBlank(latest.Message_Body__c)) {
                messageId = latest.Id;
                sections.add('Latest message\n' + latest.Message_Body__c.stripHtmlTags());
                htmlSections.add(section('Latest message', 'email_grouped_message',
                    '#F0F5FA', '#CEDBE8',
                    '<div style="border-left:3px solid #FF9900;padding:3px 0 3px 14px;' +
                    'color:#26303D;">' + html(latest.Message_Body__c.stripHtmlTags()) + '</div>'));
            }
            if (files != null && !files.isEmpty()) {
                List<String> lines = new List<String>{ 'Required files' };
                List<String> htmlFiles = new List<String>();
                for (Required_File__c file : files) {
                    if (file.Client_Notified_At__c != null) {
                        continue;
                    }
                    String line = '- ' + file.Name + (file.Urgent__c ? ' (Urgent)' : '');
                    if (!String.isBlank(file.Short_Description__c)) {
                        line += ' — ' + file.Short_Description__c.stripHtmlTags();
                    }
                    lines.add(line);
                    htmlFiles.add('<tr><td width="28" valign="top" style="padding:13px 0;' +
                        'border-bottom:1px solid #E4E7EC;"><img src="' + iconAsset('email_grouped_file') +
                        '" width="18" height="18" alt="" style="display:block;border:0;"></td>' +
                        '<td style="padding:11px 0;border-bottom:1px solid #E4E7EC;">' +
                        '<strong style="color:#102542;">' + html(file.Name) + '</strong>' +
                        (file.Urgent__c ? ' <strong style="color:#A64B00;">Urgent</strong>' : '') +
                        (String.isBlank(file.Short_Description__c) ? '' :
                            '<br><span style="color:#667085;">' +
                            html(file.Short_Description__c.stripHtmlTags()) + '</span>') +
                        '</td></tr>');
                    unnotifiedFileIds.add(file.Id);
                }
                if (!htmlFiles.isEmpty()) {
                    sections.add(String.join(lines, '\n'));
                    htmlSections.add(section('Required files', 'email_grouped_files',
                        '#F4F6F9', '#DCE3EC',
                        '<p style="margin:0 0 8px;">Please upload these files:</p>' +
                        '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0">' +
                        String.join(htmlFiles, '') + '</table>'));
                }
            }
        }

        private Messaging.SingleEmailMessage toEmail(Case record, String appLink) {
            Messaging.SingleEmailMessage email = new Messaging.SingleEmailMessage();
            email.setTargetObjectId(record.ContactId);
            email.setSaveAsActivity(false);
            email.setSubject('Action needed on case ' + record.CaseNumber);
            email.setPlainTextBody(String.join(sections, '\n\n') + '\n\nOpen your case: ' + appLink);
            email.setHtmlBody(
                '<html><body style="margin:0;padding:0;background-color:#EEF1F5;">' +
                '<div style="display:none;max-height:0;overflow:hidden;">Action needed on your case.</div>' +
                '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" bgcolor="#EEF1F5">' +
                '<tr><td align="center" style="padding:32px 12px;">' +
                '<table role="presentation" width="600" cellpadding="0" cellspacing="0" border="0" bgcolor="#FFFFFF" ' +
                'style="width:100%;max-width:600px;background-color:#FFFFFF;">' +
                '<tr><td style="padding:26px 40px 8px;"><img src="' + asset('logo') +
                '" width="150" alt="Appeals Dr" style="display:block;width:150px;height:auto;border:0;"></td></tr>' +
                '<tr><td><img src="' + asset('email_pulse') +
                '" width="600" alt="" style="display:block;width:100%;max-width:600px;height:auto;border:0;"></td></tr>' +
                '<tr><td style="font-family:Arial,Helvetica,sans-serif;padding:22px 40px 32px;' +
                'font-size:15px;line-height:24px;color:#26303D;">' +
                '<h2 style="margin:0 0 20px;font-size:27px;line-height:33px;color:#102542;">' +
                'Action needed on case ' + html(record.CaseNumber) + '</h2>' +
                '<p style="margin:0 0 14px;">Hello' +
                (String.isBlank(record.Contact.FirstName) ? '' : ' ' + html(record.Contact.FirstName)) + ',</p>' +
                '<p style="margin:0 0 18px;">To keep your case moving, please review the items below.</p>' +
                String.join(htmlSections, '') +
                '<table role="presentation" align="center" cellpadding="0" cellspacing="0" border="0">' +
                '<tr><td bgcolor="#FF9900" style="background-color:#FF9900;border-radius:4px;">' +
                '<a href="' + html(appLink) + '" style="font-family:Arial,Helvetica,sans-serif;' +
                'display:inline-block;padding:10px 20px;font-size:13px;font-weight:bold;' +
                'color:#102542;text-decoration:none;">Open your case</a></td></tr></table>' +
                '<p style="margin:26px 0 0;">Thanks,<br><strong>The Appeals Dr team</strong></p>' +
                '</td></tr><tr><td bgcolor="#102542" style="font-family:Arial,Helvetica,sans-serif;' +
                'background-color:#102542;padding:28px 40px;color:#B9C4D6;font-size:12px;line-height:19px;">' +
                '<img src="' + asset('email_logo_white') + '" width="150" alt="Appeals Dr" ' +
                'style="display:block;width:150px;height:auto;border:0;margin:0 0 16px;">' +
                social('facebook', 'https://www.facebook.com/appealsdoctor', 'Facebook') +
                social('x', 'https://x.com/appealsdoctor', 'X') +
                social('linkedin', 'https://www.linkedin.com/company/appealsdr/', 'LinkedIn') +
                social('instagram', 'https://www.instagram.com/appealsdr/', 'Instagram') +
                social('tiktok', 'https://www.tiktok.com/@appealdoctor', 'TikTok') +
                social('youtube', 'https://www.youtube.com/@AppealsDr', 'YouTube') +
                '<div style="margin-top:18px;"><a href="https://www.appealsdoctor.com/about-us" ' +
                'style="color:#B9C4D6;margin-right:16px;">About Us</a>' +
                '<a href="https://www.appealsdoctor.com/contact-us" style="color:#B9C4D6;">Contact</a></div>' +
                '<div style="text-align:center;border-top:1px solid #2C4266;padding-top:16px;margin-top:18px;">' +
                'AD SaaS Inc., doing business as Appeals Dr<br>' +
                '323 NW 4th Ave, Unit 2, Hallandale Beach, FL 33009</div>' +
                '</td></tr></table></td></tr></table></body></html>'
            );
            return email;
        }
    }

    private static String section(String title, String iconName, String background,
        String border, String body) {
        return '<table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" ' +
            'bgcolor="' + background + '" style="margin:20px 0;border:1px solid ' + border +
            ';background-color:' + background + ';border-radius:8px;">' +
            '<tr><td style="padding:18px 20px 20px;font-family:Arial,Helvetica,sans-serif;' +
            'font-size:15px;line-height:23px;color:#26303D;">' +
            '<table role="presentation" cellpadding="0" cellspacing="0" border="0" ' +
            'style="margin:0 0 13px;"><tr><td width="36" valign="middle">' +
            '<img src="' + iconAsset(iconName) + '" width="25" height="25" alt="" ' +
            'style="display:block;border:0;"></td><td valign="middle" ' +
            'style="font-family:Arial,Helvetica,sans-serif;font-size:18px;line-height:24px;' +
            'font-weight:bold;color:#102542;">' + html(title) + '</td></tr></table>' + body +
            '</td></tr></table>';
    }

    private static String html(String value) {
        return value == null ? '' : value.escapeHtml4();
    }

    private static String asset(String name) {
        return ASSETS + name + ASSET_ORG;
    }

    @TestVisible
    private static String iconAsset(String name) {
        String domain = URL.getOrgDomainUrl().getHost().replace('.my.salesforce.com', '.file.force.com');
        return 'https://' + domain + '/file-asset-public/' + name + '?oid=' + UserInfo.getOrganizationId();
    }

    private static String social(String name, String url, String label) {
        return '<a href="' + url + '" style="text-decoration:none;">' +
            '<img src="' + asset('email_icon_' + name) + '" width="24" height="24" alt="' + label +
            '" style="display:inline-block;width:24px;height:24px;border:0;margin-right:10px;"></a>';
    }

    @TestVisible
    private static String appCaseLink(Id caseId) {
        Appeals_Dr_Setting__c settings = Appeals_Dr_Setting__c.getInstance();
        String baseUrl = settings == null || String.isBlank(settings.App_Url__c)
            ? null : settings.App_Url__c.trim().replaceAll('/+$', '');
        if (String.isBlank(baseUrl) ||
            !Pattern.matches('(?i)https://[a-z0-9.-]+(:[0-9]+)?', baseUrl)) {
            return null;
        }
        return baseUrl + '/issues/' + caseId;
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
