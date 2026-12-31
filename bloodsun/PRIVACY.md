# Bloodsun privacy policy

This policy covers the Bloodsun 1.0 Windows encoder test published by
gabyrivm. Bloodsun runs on your PC. It has no account, analytics, advertising,
network connection or background service.

## What the app accesses

- The Start menu tests and the `pattern` command generate their own images.
  They use the graphics adapter and video encoder without reading your screen.
- The `list` command reads display numbers, resolutions and display modes to
  help you select a screen.
- Only the `desktop` command with an explicit display number reads that
  screen. It processes visible content in memory to measure how quickly the
  GPU can encode it. Messages, notifications and other personal information
  on that screen may be visible in the frames. Close sensitive windows before
  starting a desktop test. Bloodsun does not record audio.

## What stays on your PC

By default Bloodsun discards video after measuring it. It prints results such
as dimensions, frame timing, frame counts and compressed sizes to your
terminal. It does not create a history of tests. Your terminal may retain
output, and you can redirect it to a file.

If you explicitly use `--save`, Bloodsun writes a video file in the current
directory. Files you save are protected by the permissions of that folder.
Bloodsun does not encrypt them. Use a private folder outside cloud sync if
you want the files to stay on that device. You can view, move or delete
them using Windows. An interrupted recording may leave a partial file.

## Your choices and contact

You can close Bloodsun at any time. The app does not send frames, reports
or device information to the publisher or third parties. Microsoft handles
Store distribution under its [privacy statement](https://privacy.microsoft.com/privacystatement).

For a question about this policy, contact the maintainer through
[Bloodsun support](https://github.com/Gabyriv/bloodmoon/issues).
Posts there are public. Do not include recordings, personal details or
sensitive logs.
