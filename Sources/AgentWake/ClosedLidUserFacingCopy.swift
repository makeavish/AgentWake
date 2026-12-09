import AgentWakeCore

enum ClosedLidUserFacingCopy {
    /// What turns Lid-Closed Awake off by itself. Every item here is enforced.
    static func safetyNotice(settings: SafetySettings) -> String {
        """
        AgentWake turns this off by itself if the battery reaches \(settings.batteryFloorPercent)% while unplugged, \
        if macOS reports critical thermal pressure, or after \(settings.maxLidClosedHours) hours. \
        It then stays off until you turn it on again.

        A closed Mac cannot cool itself well in a bag. For long runs, leave it on a hard surface and plugged in.
        """
    }

    static func enableConfirmation(settings: SafetySettings, helperInstalled: Bool) -> String {
        var message = """
        While this is on, the Mac stays awake with the lid closed whenever an agent is working, \
        and sleeps normally about two minutes after the work is done.
        """
        if !helperInstalled {
            message += "\n\nThis needs a small helper that runs as an administrator. macOS will ask for your password once to install it."
        }
        message += "\n\n" + safetyNotice(settings: settings)
        return message
    }
}
