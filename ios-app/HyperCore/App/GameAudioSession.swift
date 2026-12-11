import AVFoundation
import UIKit

/// The audio session of a game, as the engine's own iOS front end sets it (`front_ios_audio_session`, and
/// iBuilderRust's `GameAppAudio.cs`): category Playback (the ring / silent switch does not mute a game),
/// 48 kHz, and an I/O buffer of 5 ms.
///
/// WHY.  The frames RemoteIO asks for in each callback follow the session's I/O buffer duration, about 21 ms by
/// default (1024 frames at 48 kHz).  The guest keeps only 4 blocks of 240 frames in flight (4 × 5 ms), so every
/// callback came up 64 frames short and was zero-filled: about 47 gaps a second, an audible crackle (device log
/// of 2026-11-19, iBuilderRust: « 2002 underruns in 2000 callbacks »).  Asked for 5 ms, the system picks the
/// nearest size it supports (about 256 frames).
///
/// WHO ELSE.  Nobody.  Checked in the engine tree (`front_ios.m` is the only caller of
/// `setPreferredIOBufferDuration`) and in the shipped host: the loadable host exports `front_ios_audio_session`
/// but it is a bare `ret`, and `hle_audio.c` only creates the Core Audio session by the first
/// `AudioOutputUnitStart` (with whatever buffer the system chose).  The app therefore sets it, BEFORE the boot:
/// `RootView` calls `configure()` when the player comes up, ahead of `ChainRunner.play`, and again whenever the
/// app becomes active while a game is on screen (the system may reset the session after an interruption).
///
/// `DM_AUDIO_MIX=1` (Documents/env.txt) opts into `mixWithOthers`, as the host's own policy header does
/// (`audio_session_policy.h`: Playback, mix only when the switch is truthy).
enum GameAudioSession {
    /// The line that was logged last, for the diagnostics.
    private(set) static var lastLine = "session audio : pas encore configurée"

    /// Configures and activates the shared session; returns the line it logged.  Main thread.  Safe to call again.
    @discardableResult
    static func configure() -> String {
        let session = AVAudioSession.sharedInstance()
        var problems = ""
        let mix = Self.mixWanted
        do {
            try session.setCategory(.playback, mode: .default, options: mix ? [.mixWithOthers] : [])
        } catch { problems += " [ROUGE] catégorie : \(error.localizedDescription)" }
        // tvOS: only the category + activation are certain there; the preferred-rate/buffer
        // selectors are iPhone tuning (the TV's HDMI output picks its own) and an absent
        // selector would take the whole app down on the Play tap.
        if !DeviceCompat.isTV {
            try? session.setPreferredSampleRate(48_000)
            do { try session.setPreferredIOBufferDuration(0.005) }
            catch { problems += " [ROUGE] durée du tampon E/S : \(error.localizedDescription)" }
        }
        do { try session.setActive(true) }
        catch { problems += " [ROUGE] activation : \(error.localizedDescription)" }
        let line = String(format: "session audio : %.0f Hz, tampon E/S %.2f ms (demandé : 5 ms), %d canal(aux) de sortie, mélange %@%@",
                          session.sampleRate, session.ioBufferDuration * 1000, session.outputNumberOfChannels, mix ? "oui" : "non", problems)
        lastLine = line
        NSLog("[audio] %@", line)
        RunJournal.app(line)
        return line
    }

    private static var mixWanted: Bool {
        guard let p = getenv("DM_AUDIO_MIX") else { return false }
        return atoi(p) != 0
    }
}
