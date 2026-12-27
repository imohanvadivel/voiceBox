"""Speech-to-text engines built on the transformers ASR pipeline.

- `WhisperEngine`         Whisper / distil-whisper (`WhisperForConditionalGeneration`) with
                          language detection, translate task and segment timestamps.
- `PipelineASREngine`     any other `automatic-speech-recognition` model (wav2vec2 CTC, ...).
"""

from __future__ import annotations

import logging
from typing import Any

import numpy as np

from .. import params as P
from .base import STTEngine, Transcription, dtype_kwargs, resample

log = logging.getLogger("voicebox.engines.stt")

TARGET_SR = 16000

# Whisper language names (as used by generation_config.lang_to_id) -> ISO codes.
_LANG_NAME_TO_CODE: dict[str, str] = {
    "english": "en", "chinese": "zh", "german": "de", "spanish": "es", "russian": "ru",
    "korean": "ko", "french": "fr", "japanese": "ja", "portuguese": "pt", "turkish": "tr",
    "polish": "pl", "catalan": "ca", "dutch": "nl", "arabic": "ar", "swedish": "sv",
    "italian": "it", "indonesian": "id", "hindi": "hi", "finnish": "fi", "vietnamese": "vi",
    "hebrew": "he", "ukrainian": "uk", "greek": "el", "malay": "ms", "czech": "cs",
    "romanian": "ro", "danish": "da", "hungarian": "hu", "tamil": "ta", "norwegian": "no",
    "thai": "th", "urdu": "ur", "croatian": "hr", "bulgarian": "bg", "lithuanian": "lt",
    "latin": "la", "welsh": "cy", "slovak": "sk", "persian": "fa", "latvian": "lv",
    "bengali": "bn", "serbian": "sr", "slovenian": "sl", "estonian": "et",
}


# Whisper's decoder holds 448 positions; like openai-whisper, keep at most the last 223 prompt tokens.
_MAX_PROMPT_TOKENS = 223


def timestamp_mode(timestamps: Any) -> str:
    """Normalise the engine's `timestamps` argument: bool (legacy) or 'none' | 'segment' | 'word'."""
    if isinstance(timestamps, str):
        mode = timestamps.strip().lower()
        return mode if mode in ("none", "segment", "word") else ("segment" if mode in ("true", "1") else "none")
    return "segment" if timestamps else "none"


def _clean_segments(chunks: list[dict[str, Any]] | None, duration: float) -> list[dict[str, Any]]:
    segments: list[dict[str, Any]] = []
    for ch in chunks or []:
        text = (ch.get("text") or "").strip()
        if not text:
            continue
        start, end = (ch.get("timestamp") or (None, None))[:2]
        start = float(start) if start is not None else (segments[-1]["end"] if segments else 0.0)
        end = float(end) if end is not None else duration
        segments.append({"start": round(start, 3), "end": round(max(end, start), 3), "text": text})
    return segments


class _ASRPipelineEngine(STTEngine):
    chunk_length_s = 30

    def _audio16k(self, audio: np.ndarray, sample_rate: int) -> np.ndarray:
        return resample(audio, int(sample_rate), TARGET_SR)

    def unload(self) -> None:
        self.pipe = None
        super().unload()


class WhisperEngine(_ASRPipelineEngine):
    def load(self) -> None:
        import torch
        from transformers import AutoProcessor, WhisperForConditionalGeneration, pipeline

        self.processor = AutoProcessor.from_pretrained(self.model_id)
        self.model = WhisperForConditionalGeneration.from_pretrained(
            self.model_id, **dtype_kwargs(), low_cpu_mem_usage=True
        ).to(self.device).eval()
        self.pipe = pipeline(
            "automatic-speech-recognition",
            model=self.model,
            tokenizer=self.processor.tokenizer,
            feature_extractor=self.processor.feature_extractor,
            **dtype_kwargs(),
            device=self.device,
        )
        gc = self.model.generation_config
        self._multilingual = bool(getattr(gc, "is_multilingual", False) or getattr(gc, "lang_to_id", None))
        self._id_to_lang = {v: k.strip("<|>") for k, v in (getattr(gc, "lang_to_id", None) or {}).items()}

    @staticmethod
    def _normalise_language(language: str | None) -> str | None:
        if not language:
            return None
        lang = language.strip().lower()
        if lang in ("auto", "detect", ""):
            return None
        return _LANG_NAME_TO_CODE.get(lang, lang.split("-")[0].split("_")[0])

    def _detect_language(self, audio: np.ndarray) -> str | None:
        """Detect the spoken language from the first 30s (multilingual checkpoints only)."""
        if not self._multilingual or not self._id_to_lang:
            return None
        import torch

        feats = self.processor.feature_extractor(
            audio[: TARGET_SR * 30], sampling_rate=TARGET_SR, return_tensors="pt"
        ).input_features.to(self.device, dtype=torch.float32)
        with torch.inference_mode():
            lang_ids = self.model.detect_language(feats)
        return self._id_to_lang.get(int(lang_ids.reshape(-1)[0]))

    def _prompt_ids(self, prompt: str):
        ids = self.processor.get_prompt_ids(prompt, return_tensors="pt")
        if ids.shape[-1] > _MAX_PROMPT_TOKENS + 1:  # keep <|startofprev|> plus the most recent tokens
            import torch

            ids = torch.cat([ids[:1], ids[-_MAX_PROMPT_TOKENS:]])
        return ids.to(self.device)

    def transcribe(
        self,
        audio: np.ndarray,
        sample_rate: int,
        language: str | None = None,
        timestamps: bool | str = False,
        task: str = "transcribe",
        params: dict[str, Any] | None = None,
    ) -> Transcription:
        params = params or {}
        mode = timestamp_mode(params.get("timestamps", timestamps))
        audio = self._audio16k(audio, sample_rate)
        duration = audio.size / TARGET_SR
        if audio.size == 0:
            return {"text": "", "language": self._normalise_language(language), "segments": []}
        lang = self._normalise_language(language)
        task = task if task in ("transcribe", "translate") else "transcribe"

        def run() -> Transcription:
            detected = lang
            gen: dict[str, Any] = {}
            # Forward an explicit 1 too: some checkpoints' generation config defaults to beam search.
            if "num_beams" in params:
                gen["num_beams"] = int(params["num_beams"])
            if params.get("temperature"):
                # WhisperGenerationMixin samples when temperature > 0 (and then uses num_beams=1).
                gen["temperature"] = float(params["temperature"])
            if params.get("initial_prompt"):
                gen["prompt_ids"] = self._prompt_ids(params["initial_prompt"])
            if self._multilingual:
                if detected is None:
                    try:
                        detected = self._detect_language(audio)
                    except Exception as exc:  # noqa: BLE001 - detection is a nicety
                        if self.device != "cpu":
                            raise
                        log.info("language detection failed: %s", exc)
                if detected:
                    gen["language"] = detected
                gen["task"] = task
            elif lang and lang != "en":
                log.info("%s is English-only; ignoring language=%s", self.model_id, lang)
            def call(ts: str) -> dict[str, Any]:
                return self.pipe(
                    {"raw": audio, "sampling_rate": TARGET_SR},
                    chunk_length_s=self.chunk_length_s if duration > self.chunk_length_s else None,
                    batch_size=4,
                    return_timestamps={"none": False, "segment": True, "word": "word"}[ts],
                    generate_kwargs=dict(gen),
                )

            ts = mode
            if ts == "word" and not getattr(self.model.generation_config, "alignment_heads", None):
                ts = "segment"  # word timings need cross-attention alignment heads
            out = call(ts)
            text = (out.get("text") or "").strip()
            segments = _clean_segments(out.get("chunks"), duration) if ts != "none" else []
            if ts != "none" and not segments and text:
                segments = [{"start": 0.0, "end": round(duration, 3), "text": text}]
            return {
                "text": text,
                "language": detected or ("en" if not self._multilingual else None),
                "segments": segments,
            }

        return self._run_with_fallback(run)


class PipelineASREngine(_ASRPipelineEngine):
    """Generic ASR via `pipeline("automatic-speech-recognition")` (e.g. wav2vec2 CTC)."""

    def load(self) -> None:
        import torch
        from transformers import pipeline

        self.pipe = pipeline(
            "automatic-speech-recognition", model=self.model_id, device=self.device, **dtype_kwargs()
        )

    def transcribe(self, audio, sample_rate, language=None, timestamps=False, task="transcribe", params=None):
        params = params or {}
        mode = timestamp_mode(params.get("timestamps", timestamps))
        timestamps = mode != "none"
        audio = self._audio16k(audio, sample_rate)
        duration = audio.size / TARGET_SR
        if audio.size == 0:
            return {"text": "", "language": language, "segments": []}

        def run() -> Transcription:
            kwargs: dict[str, Any] = {}
            if duration > self.chunk_length_s:
                kwargs["chunk_length_s"] = self.chunk_length_s
            if timestamps:
                kwargs["return_timestamps"] = "word"
            try:
                out = self.pipe({"raw": audio, "sampling_rate": TARGET_SR}, **kwargs)
            except Exception:  # noqa: BLE001 - some models don't support timestamps/chunking
                if not kwargs:
                    raise
                out = self.pipe({"raw": audio, "sampling_rate": TARGET_SR})
            text = (out.get("text") or "").strip()
            segments = _clean_segments(out.get("chunks"), duration) if timestamps else []
            if timestamps and segments:
                if mode == "segment":
                    segments = _merge_words(segments)
            elif timestamps and text:
                segments = [{"start": 0.0, "end": round(duration, 3), "text": text}]
            return {"text": text, "language": language, "segments": segments}

        return self._run_with_fallback(run)


def _merge_words(words: list[dict[str, Any]], max_gap: float = 0.6, max_len: float = 8.0) -> list[dict[str, Any]]:
    """Group word-level timestamps into phrase segments."""
    segments: list[dict[str, Any]] = []
    for w in words:
        if segments and w["start"] - segments[-1]["end"] <= max_gap and w["end"] - segments[-1]["start"] <= max_len:
            segments[-1]["end"] = w["end"]
            segments[-1]["text"] += " " + w["text"]
        else:
            segments.append(dict(w))
    return segments


# =============================================================================== capabilities
#
# Verified against transformers 4.57:
# - AutomaticSpeechRecognitionPipeline accepts return_timestamps True (segments) or "word" for
#   Whisper ("word" uses cross-attention DTW and needs generation_config.alignment_heads) and
#   "char"/"word" for CTC models; other seq2seq models raise for any timestamps.
# - WhisperGenerationMixin.generate takes num_beams, temperature (do_sample = temperature > 0,
#   which also forces num_beams = 1) and prompt_ids from WhisperProcessor.get_prompt_ids.

_CTC_TYPES = {
    "wav2vec2", "wav2vec2-bert", "wav2vec2-conformer", "hubert", "wavlm", "data2vec-audio", "sew", "sew-d",
    "unispeech", "unispeech-sat", "mctct", "parakeet_ctc",
}
_SEQ2SEQ_TYPES = {"speech_to_text", "speech-encoder-decoder", "moonshine"}

_TIMESTAMP_HELP = "Show when each part was said. Words gives one entry per word."


def _timestamps_param(word: bool) -> P.Param:
    options = [("none", "Off"), ("segment", "Segments")] + ([("word", "Words")] if word else [])
    return P.enum("timestamps", "Timestamps", options, "none", group="basic",
                  help=_TIMESTAMP_HELP if word else "Show when each part was said.")


def whisper_capabilities(model: dict[str, Any], voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    model_id = model.get("id") or ""
    gen = P.snapshot_json(model_id, "generation_config.json")
    # Every curated Whisper ships alignment heads; for a repo that isn't downloaded yet we can't
    # tell, so offer word timings (the engine falls back to segments when they're missing).
    word = gen is None or bool(gen.get("alignment_heads"))
    beams = int((gen or {}).get("num_beams") or 1)
    parameters = [
        _timestamps_param(word),
        P.number("num_beams", "Beam size", kind="int", min=1, max=5, step=1, default=max(1, min(beams, 5)),
                 help="Compare several candidate transcripts and keep the best. Slower; can help with "
                      "unclear audio. Ignored when Temperature is above 0."),
        P.string("initial_prompt", "Vocabulary hint", max_length=400,
                 help="Names, jargon or spellings to expect, e.g. “VoiceBox, Kokoro, MPS”. "
                      "Whisper reads it as text that came just before the recording."),
        P.number("temperature", "Temperature", min=0.0, max=1.0, step=0.1, default=0.0,
                 help="0 picks the most likely words (recommended). Higher values sample, which adds "
                      "randomness and turns beam search off."),
    ]
    return {"parameters": parameters, "samples": []}


def asr_capabilities(model: dict[str, Any], voice: str | None = None, language: str | None = None) -> dict[str, Any]:
    cfg = P.snapshot_json(model.get("id") or "", "config.json") or {}
    mtype = str(cfg.get("model_type") or "").lower()
    if mtype in _SEQ2SEQ_TYPES:
        parameters: list[P.Param] = []
    else:
        # CTC models (and models we can't inspect yet) give word timings; Segments groups them.
        parameters = [_timestamps_param(True)]
    return {"parameters": parameters, "samples": []}
