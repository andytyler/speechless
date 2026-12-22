<p align="center">
  <a href="https://speechless.andy-t.chatgpt.site/"><img src="docs/speechless.jpg" width="430" alt="Speechless"></a>
</p>

<h1 align="center">Type without a sound.</h1>

<p align="center">
  Speechless reads your lips using your Mac’s camera.<br>
  Your words appear under the notch as you speak. The microphone stays off.
</p>

<p align="center">
  <strong><a href="https://speechless.andy-t.chatgpt.site/download/">Download for Mac</a></strong> ·
  <a href="https://speechless.andy-t.chatgpt.site/#demo">Watch the demo</a> ·
  <a href="https://speechless.andy-t.chatgpt.site/blog/">How I cracked silent transcription</a>
</p>

<p align="center">Apple silicon · macOS 14 or later · English</p>

<p align="center">
  <a href="https://speechless.andy-t.chatgpt.site/blog/#dictation"><img src="docs/dictation.gif" width="672" alt="Speechless reads a silent Photo Booth clip and finishes the question “Where are all of the unicorns?”"></a><br>
  <em>A real four-second Photo Booth test, with the close-up added. Watch the last word change.</em>
</p>

## Try it

1. [Download Speechless](https://speechless.andy-t.chatgpt.site/download/), drag it into **Applications** and open it. Allow Accessibility and camera access when prompted. Everything you need for offline dictation is included.
2. Click in a text field and hold the right <img src="docs/option.svg" width="40" align="middle" alt="Option"> key. When the silver drop flashes red, speak very quietly. Keep your face in view and move your lips naturally.
3. Release to paste at your cursor. Press **Esc** to cancel.

**Automatic punctuation** is on by default. You can turn it off in the Speechless menu, alongside sounds and haptics.

If setup hasn’t advanced after you’ve enabled Accessibility or Camera, click **Next** to check again. If Accessibility still appears off, remove the old entry in Settings and add Speechless from Applications.

## Go hands-free

Double-tap **Right Option**. The silver drop detaches from the notch and stays there while you dictate. Tap once more to finish.

<p align="center">
  <img src="docs/drip.gif" width="672" alt="Hands-free animation with the sample caption “Can you hear me? No? Good, it’s working.”">
</p>

## What stays on your Mac?

Speechless reads your lips and adds punctuation on your Mac. It keeps no dictation history. Your clipboard and the app you paste into can retain the text.

**Playground** lets you try a sentence without saving or pasting anything.

**Practise six phrases** is an optional way to help train Speechless. Each set draws six prompts from 66 and skips the previous set on this Mac. Hold Right Option for each phrase. Speechless checks your words on device and asks you to retry a mismatch. Once all six match and you release the key, it sends the six silent mouth clips and their sentence IDs together. **Skip** discards an unfinished set. Speechless confirms receipt after the server accepts all six clips. To withdraw a shared set along with any others sent from this Mac, choose **Settings → Remove shared clips** in the Speechless menu.

---

## Build locally

Use Xcode command line tools with Swift 5.10 or later and native arm64 Python 3.12.

Run the conversion once before building or packaging. It verifies the 4.85 GB [original FLARE checkpoint](https://huggingface.co/Anony94/FLARE-checkpoints/tree/4274a85d71186eda7ac425e13e0de27596b3265a), extracts the FP16 reader, fetches the tracker and punctuation files, and checks the results against `script/flare.sha256`. To reuse a downloaded checkpoint, pass `--source /path/to/checkpoint_last.pt`. The output defaults to `.build/flare-large-mit`. To reuse verified assets in another checkout, set `SPEECHLESS_FLARE_DIR` to that directory. The packaged app requires no separate downloads.

```sh
./script/setup_runtime.sh
"$HOME/Library/Application Support/Speechless/Runtime/bin/python3" -B script/convert_flare.py
SPEECHLESS_TEST_FLARE_DIR="$PWD/.build/flare-large-mit" swift test
"$HOME/Library/Application Support/Speechless/Runtime/bin/python3" -B -m unittest discover -s Tests/Engine
./script/build_and_run.sh
```

The build uses an Apple Development identity by default. For an ad hoc local build, run `SPEECHLESS_SIGN_IDENTITY=- ./script/build_and_run.sh`. The app reads the assets directly from its signed bundle.

## Package a release

Install zstd and dmgbuild 2.0.0. Select your own Developer ID Application identity with `SPEECHLESS_SIGN_IDENTITY` and your Keychain profile with `SPEECHLESS_NOTARY_PROFILE`. Use a fresh directory outside the checkout.

```sh
export SPEECHLESS_STAGE="$(mktemp -d /private/tmp/speechless.XXXXXXXX)/Build.noindex"
export SPEECHLESS_RUNTIME="$SPEECHLESS_STAGE/Runtime"
python3.12 script/prepare_runtime.py "$SPEECHLESS_RUNTIME"
./script/distribute.sh assemble
./script/distribute.sh image
./script/distribute.sh submit
./script/distribute.sh staple
```

The last step waits for Apple, staples the ticket and verifies the disk image and app with Gatekeeper.

## Licence

Speechless is [MIT licensed](LICENSE). [Third-party credits and model terms](THIRD_PARTY.md) cover the bundled dependencies and models.

[Website](https://speechless.andy-t.chatgpt.site/) · [Releases](https://github.com/andytyler/speechless/releases) · [Get in touch](https://x.com/Andy_AJT)
