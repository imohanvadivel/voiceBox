/// Editor text before a model's own samples are available.
///
/// Samples, markup and tips come from the service (`GET /models/{id}/capabilities`), which owns
/// the engine code that interprets the text. This neutral passage is only used when no model is
/// selected, the service isn't ready, or the model offers no samples. It avoids markup, digits and
/// symbols so every engine reads it correctly.
enum SpeakSamples {
    static let starter = """
    Hello, and welcome to VoiceBox. Type or paste any text here, choose a voice, and press Generate to hear it.
    """
}
