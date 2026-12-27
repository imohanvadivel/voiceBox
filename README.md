# VoiceBox

Text to speech and speech to text that run entirely on your Mac. No cloud, no account.

**Try open-weight speech models straight from Hugging Face.** Find one in the app, download it and use it right away.

**[Download for macOS](https://github.com/imohanvadivel/voiceBox/releases/latest)** · macOS 14 or later · Apple silicon

![VoiceBox reading text aloud, with earlier takes in the history](docs/media/hero.png)

## See it in action

<table>
  <tr>
    <th>Text to speech</th>
    <th>Speech to text</th>
  </tr>
  <tr>
    <td><video src="https://github.com/user-attachments/assets/1619868d-ee66-436f-8049-0afb4985ded5" controls></video></td>
    <td><video src="https://github.com/user-attachments/assets/c05bf0a4-957c-472c-a43f-7dfed5245011" controls></video></td>
  </tr>
</table>

## Try models from Hugging Face

Search Hugging Face without leaving VoiceBox, for text to speech or speech to text. Download a model, select **Use**, and try it on your own text or audio.

The search shows only models that VoiceBox can run, including the Kokoro, MMS, Bark, SpeechT5, Whisper and wav2vec2 families. See [supported models](docs/DEVELOPMENT.md#supported-model-families) for details.

![Choosing a speech model](docs/media/models.png)

## What it does

- **Speak:** turn text into natural speech. Pick a voice and speed, and keep every take.
- **Transcribe:** record or drop in an audio file. Get timestamps, translate to English, and export as TXT, SRT or VTT.
- **Stay private:** once a model is downloaded, everything works offline.

## Get started

1. [Download VoiceBox](https://github.com/imohanvadivel/voiceBox/releases/latest), unzip it and move it to Applications.
2. Open it and click **Set Up VoiceBox**. This takes a few minutes and about 3 GB of disk space.
3. Pick a model, type something and press <kbd>⌘</kbd> <kbd>↩</kbd>.

| Shortcut | Action |
| --- | --- |
| <kbd>⌘</kbd> <kbd>↩</kbd> | Generate or transcribe |
| <kbd>Space</kbd> | Play or pause |
| <kbd>⌘</kbd> <kbd>R</kbd> | Record |
| <kbd>⌘</kbd> <kbd>O</kbd> | Open an audio file |
| <kbd>⌘</kbd> <kbd>1</kbd> / <kbd>⌘</kbd> <kbd>2</kbd> | Switch between speech and transcription |

## Build from source

```bash
git clone https://github.com/imohanvadivel/voiceBox.git
cd voiceBox
make open
```

See the [developer guide](docs/DEVELOPMENT.md) for the architecture, supported models and tests.
