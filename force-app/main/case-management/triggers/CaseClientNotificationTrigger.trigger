trigger CaseClientNotificationTrigger on Case (after update) {
    CaseClientNotification.onUpdate(Trigger.new, Trigger.oldMap);
}
