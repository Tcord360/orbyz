<img src="icon.png" width="128" alt="">

# Orbyz

A Mac assistant that sees your screen and uses the mouse and keyboard, with your own Gemini key or a local model.

## Install
Download `Orbyz.zip` from the latest release, unzip it and move Orbyz to Applications. Needs macOS 14 or newer.

The app is signed with the author's own certificate and is not notarised by Apple, so macOS blocks it the first time. If you trust it, go to System Settings → Privacy & Security and choose Open Anyway, or build it yourself.

To update, open Settings → Updates → Check for updates. Your settings and keys are kept.

## Start
1. Open Orbyz from Applications or Spotlight.
2. Allow **Accessibility** and **Screen Recording** when asked, then quit and reopen it.
3. In Settings, add a Gemini key, or choose a local server and model.

Press Control-Option-Space anywhere to open the orb; change the shortcut in Settings. The menu bar icon has Settings and Check for Updates.

- Ask a question and it answers without looking at or touching your Mac.
- Ask it to open, hide or quit an app, or open a website, and it does so instantly without looking at your screen.
- Give it a task and the orb glides to the corner while it works. Drag it wherever you like.
- Turn on "Talk instead of typing" in Settings to have it listen as soon as it opens. It listens again after each answer.
- Turn on "Always listening" as well to keep the microphone on until you close the orb. It pauses only while the orb talks. During a task you can say "pause" or "stop". Anything it hears nearby is treated as a request and sent to your model, so close the orb when you are done.

## Staying in control
- Each time you open the orb, a new conversation starts. Earlier ones are under History (the clock) in the chat window. They stay on your Mac as text for 30 days, 5 GB at most.
- "Open Safari", "quit Notes" or "go to wikipedia.org" is done at once, without asking the AI.
- Set "I speak" to Automatic to talk in either of your Mac's first two languages. Orbyz works out which one per sentence.
- Turn on "Hide from the Dock" to keep Orbyz only in the menu bar.
- Turn on "Only close when I say so" to keep the orb open until you close it or say "goodbye".
- Turn on "Work without asking first" to let Orbyz send, delete and change things without a warning. It still asks about purchases and passwords, and when Google requires it.
- With Blender installed, ask for a 3D model and Orbyz writes one script for it, instead of clicking through Blender. Models are saved in "Orbyz Models" in your home folder.
- Turn on "Read the screen as text first" for faster steps: a screenshot is only sent when the text is not enough. Google's own computer-use safety checks need screenshots, so in this mode only the checks built into Orbyz apply.
- Turn on "Interrupt by talking" in Settings to talk through an answer. Say "stop" to only silence it.
- Under Settings → Voice, choose who reads answers aloud: this Mac's voice, an AI voice on this Mac (one 122 MB download, works offline, 31 languages) or an AI voice from Google with your Gemini key.
- Press **Esc twice** to stop. Move the mouse to pause, then say "continue" (or "stop"), or click the button. The microphone is on only while the orb is listening or a task is paused, unless you turn on Always listening.
- It asks before steps that look risky: sending, buying, deleting, changing system settings, using a terminal or a password manager. The check reads button names, so it can miss some. "Ask before every step" is the strictest setting.
- It does not type into password fields that macOS marks as such.

## Privacy
- Gemini: your messages go to Google, and screenshots and on-screen text only while it uses your Mac. All are sent with `store: false`. Google's terms for your plan still apply.
- Local server: nothing leaves this Mac if the address is 127.0.0.1.
- Keys are stored unencrypted in `~/Library/Application Support/Deskhand`, readable only by your user account. Other programs you run could read them, so set a spending limit on the key. Speech is recognised on this Mac.

## Local models
Start the server in LM Studio (Developer tab) or open Ollama. The model must support images and tools, with a context length of 16,000 or more.

## Rebuild
Run `./build.sh` (needs Xcode), then move the new `Orbyz.app` to Applications, replacing the old one. Builds are signed with the "Orbyz Signing" certificate in your login Keychain, so macOS keeps the permissions. Without that certificate, you must allow them again after each build.

Tests: `/Applications/Orbyz.app/Contents/MacOS/Orbyz --selftest rules`, or `gemini-mock http://127.0.0.1:18765` with `python3 tests/mock_gemini.py 18765` running.

## Release a new version
Change `VERSION`, commit, then run `./release.sh`. It needs the signing certificate and GitHub's `gh` tool. Installed copies only accept updates signed with the same certificate. Back it up: in Keychain Access, export "Orbyz Signing" with its private key as a .p12 file, and never put that file in this repo.

## Built with
- [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) (Apache 2.0) and [ONNX Runtime](https://github.com/microsoft/onnxruntime) (MIT) run the local voice. `build.sh` downloads them once and checks them.
- [Supertonic 3](https://github.com/supertone-inc/supertonic) by Supertone Inc. is the local voice. The app downloads it only when you ask.
