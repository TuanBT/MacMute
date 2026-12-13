import Foundation

/// Decides whether a microphone that just lost our mute in the middle of a call is worth
/// asking Teams about before the mute goes back on, instead of after.
///
/// The mute used to go back at once, about 8 ms later, and Teams was asked then. With
/// some microphones that spoils the answer: in some calls Teams moves its own mute to
/// match the K30's, so putting the mute back also muted Teams again, and Teams, asked a
/// quarter of a second later, said "muted". Unmuting inside Teams did nothing, however
/// often it was tried. On 13 December and twice on 11 November it was tried two or three
/// times before the user gave up and unmuted from this app's menu.
///
/// Asking first leaves the microphone open for `window`, so it is kept for when the user
/// may really have done it. The mute also comes off with nobody unmuting: on 20 November
/// that happened to the built-in microphone eleven times while the user stayed muted,
/// twice just as a device came or went. Those must go on being closed at once.
public enum ReopenedMic {

    /// How long Teams is given to show an unmute made inside it. In the calls where
    /// following it worked, the label had flipped as little as 40 ms after the device.
    public static let window: TimeInterval = 0.25

    /// How recently the user must have clicked or typed for this to be their doing.
    public static let inputWindow: TimeInterval = 1

    /// The first seconds of a call are Teams writing the device as it joins, right after
    /// the click on Join.
    public static let joining: TimeInterval = 3

    public static func mayBeTheUser(sinceInput: TimeInterval, callAge: TimeInterval,
                                    isSwitching: Bool) -> Bool {
        sinceInput < inputWindow && callAge > joining && !isSwitching
    }
}
