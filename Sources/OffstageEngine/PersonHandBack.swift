/// How a page call of a session whose pages are in the person's window waits for them to hand the page back (the human
/// lease, ofs-ml8.4; docs/architecture.md, "The human lease").
///
/// An action of a revealed session waits briefly for the hand-back and is then refused (`EngineError.humanActive`): the
/// engine's own short wait. A credential fill the person approved while the window was open (`sign_in`, `fill_totp`) must
/// not fail for that: its tool binds `limit` to the call's own limit around the engine call, and the engine then waits up
/// to that long for the person to close the window before it fills, and tells `waited` how long it waited, so the reply
/// can say so. Nothing else binds it, so no other call waits longer than the brief wait.
public enum PersonHandBack {
    /// How long a page call may wait for the person's hand-back before it is refused; nil for the engine's brief wait.
    @TaskLocal public static var limit: Duration?
    /// Told once, with how long the call waited, when a call waited for the person to hand the page back and then went on.
    @TaskLocal public static var waited: (@Sendable (Duration) -> Void)?
}
