# VoiceBox

Text to speech and speech to text that run entirely on your Mac. No cloud, no account.

**[Download for macOS](https://github.com/imohanvadivel/voiceBox/releases/latest)** · macOS 14 or later · Apple silicon

![VoiceBox reading text aloud, with earlier takes in the history](docs/media/hero.png)

## See it in action

| Text to speech | Speech to text |
| :---: | :---: |
| [![Typing text, generating speech and playing it](docs/media/speak.webp)](docs/media/speak.mp4?raw=true) | [![Transcribing an audio file and following along](docs/media/transcribe.webp)](docs/media/transcribe.mp4?raw=true) |
| [Download with sound](docs/media/speak.mp4?raw=true) | [Download with sound](docs/media/transcribe.mp4?raw=true) |

## What it does

- **Speak:** turn text into natural speech. Pick a voice and speed, and keep every take.
- **Transcribe:** record or drop in an audio file. Get timestamps, translate to English, and export as TXT, SRT or VTT.
- **Choose your model:** start with Kokoro and Whisper, or browse Hugging Face for more.
- **Stay private:** once a model is downloaded, everything works offline.

![Choosing a speech model](docs/media/models.png)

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
