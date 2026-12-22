# Speechless

Dictate on your Mac by moving your lips. Speechless reads the camera on device, shows live captions below the notch and pastes the finished sentence at your cursor. It never uses the microphone.

[Download for Mac](https://speechless.andy-t.chatgpt.site/download/) · [Website](https://speechless.andy-t.chatgpt.site/) · [Releases](https://github.com/andytyler/speechless/releases)

## Get started

On an Apple silicon Mac running macOS 14 or later, drag Speechless into Applications. Allow Accessibility and camera access when prompted. All files needed for dictation are included. Speechless shows **Getting ready…** while the reader starts. **Automatic punctuation** is on by default. Toggle it in the menu bar at any time between dictations.

1. Place the cursor in a text field and hold **Right Option**.
2. Wait for the red flash. Speak very quietly and naturally. Keep your face in view.
3. Release to copy and paste. Press **Esc** to cancel.

Double-tap Right Option for hands-free dictation. Tap it again to finish. The menu bar lets you change punctuation, sounds and haptics.

## Practice and training

Playground lets you try a sentence without saving or pasting anything. Choose **Practise six phrases** to help improve Speechless. Each set draws six prompts from 66 and skips the previous set on this Mac.

Hold Right Option to record and share each prompted phrase. Speechless checks your words on device and asks you to retry a mismatch. After all six match and you release the key, it sends the silent mouth clips and their sentence IDs together. **Skip** discards the unfinished set.

Speechless keeps no everyday dictation history. Your clipboard and the app you paste into can retain the text.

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
