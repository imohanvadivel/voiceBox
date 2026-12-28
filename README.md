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

Open the model picker and choose **Browse other models…**. Search by name or paste a Hugging Face link or ID like `facebook/mms-tts-tam`. Download a model, select **Use**, and try it on your own text or audio.

VoiceBox filters results for [supported speech models](docs/DEVELOPMENT.md#supported-model-families), including Kokoro, MMS, Bark, SpeechT5, Whisper and wav2vec2. Models requiring custom Python code or a different runtime need a separate engine.

![Choosing a speech model](docs/media/models.png)

## What it does

- **Speak:** turn text into natural speech. Pick a voice and speed, and keep every take.
- **Transcribe:** record or drop in an audio file. Get timestamps, translate to English, and export as TXT, SRT or VTT.
- **Stay private:** once a model is downloaded, everything works offline.

## Get started

1. [Download VoiceBox](https://github.com/imohanvadivel/voiceBox/releases/latest), unzip it and move it to Applications.
2. Open it and click **Set Up VoiceBox**. The speech engine takes a few minutes to install and uses about 1 GB on disk.
3. Add Kokoro for speech (356 MB), Whisper Tiny for transcription (156 MB), or both. For speech, type something and press <kbd>⌘</kbd> <kbd>↩</kbd>.

**Storage** — Settings → Models shows disk use for the engine, downloads and history. The status bar shows RAM. Ejecting a model frees memory and keeps it on disk. To reclaim disk space, use the model’s menu to delete it.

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
